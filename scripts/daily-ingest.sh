#!/bin/zsh
# A5N daily ingest driver. Meant to be run by a scheduler, but running it by
# hand does exactly the same thing.
#
# ARCHITECTURE. An earlier design ran one big headless agent that did
# discovery, dedup, copying, page writing and a result signature, with a
# wholesale rollback on failure. Every week it produced a new choreography
# failure: a background wait ceiling cut finished runs, a backticked
# signature line voided twelve processed sessions, a turn ending killed work
# in flight and the rollback threw away a full day. The principle now:
# ORCHESTRATION IS DETERMINISTIC, THE MODEL ONLY WORKS AT THE LEAF.
#
#   Layer 1  capture: ingest-discover.py capture (pure Python, no LLM).
#            New raws plus deterministic skip lines, one commit. This is the
#            only time critical work (agents delete transcripts after ~30
#            days); page writing has no deadline.
#   Layer 2  processing: one INDEPENDENT, synchronous claude -p worker PER
#            SESSION from the queue (subagents and scheduling disallowed).
#            The moment a unit finishes, ingest-verify.py checks the
#            ARTIFACT (no signature, no claim). Pass: the unit is committed
#            IMMEDIATELY. Fail: only THAT unit's leftovers are reset,
#            sibling units are already safe in their own commits. A failed
#            unit stays queued and retries tomorrow by itself (state is the
#            vault: raw present with no id trace means queued).
#
#   On an empty day the model is never invoked. Silence is success, a
#   notification only fires on failure, or when the CLI sign-in is ending.
#
# Every setting comes from config.ini through scripts/config.py. Without a
# config file this script refuses to start, which is what keeps a checkout of
# A5N from touching a real vault by accident.
#
# Testing: point A5N_CONFIG at a scratch config, and use A5N_MAX_UNITS /
# A5N_UNIT_TIMEOUT / A5N_NO_NOTIFY to keep the run small and quiet.
#
# With [sync] enabled the run also pulls before work, copies raw files both
# ways, pushes after every commit and holds a lock ref on the remote while
# workers run; scripts/lib/sync.sh has the details and the reasons.
# A5N_SYNC_WAIT / A5N_SYNC_POLL / A5N_SYNC_RETRY_DELAY shorten its waits in
# tests, and A5N_LOCK_WAIT / A5N_LOCK_POLL the wait for the local lock
# (scripts/lib/common.sh).

# zsh runs the user's .zshenv before this line, and what it sets reaches
# every line below. With KSH_GLOB the running driver check in
# lib/common.sh matched nothing, and a waiting job took a live run's lock;
# with SH_GLOB lib/common.sh and lib/sync.sh did not even parse, and every
# ingest logged a lock nobody held and skipped. -R resets every option, not
# only the ones plain emulation resets: that one leaves FORCE_FLOAT, which
# turns the lock's age into a float and its comparison into an error. No
# emulation touches aliases, functions or SECONDS: an alias or a function
# named ps fooled the running driver check just the same, and a float
# SECONDS (typeset -F) ended every wait at its first look. \builtin, since
# an alias or a function the .zshenv gave one of these names would run in
# its place: a no-op emulate left SH_GLOB set (found by Codex). A function
# named builtin, or a global alias, still gets past this; a .zshenv can run
# any code before this line, and the reset is for what one sets by
# accident. Variables, PATH among them, stay as the .zshenv set them. zsh -x
# traces up to here only; a setopt xtrace below this line traces the rest.
\builtin emulate -R zsh
\builtin unalias -m '*'
\builtin unfunction -m '*' 2>/dev/null
\builtin typeset -i SECONDS
set -u

SCRIPT_DIR="${0:A:h}"
REPO="${SCRIPT_DIR:h}"

if ! CONFIG_EXPORTS="$(python3 "$SCRIPT_DIR/config.py" --sh 2>&1)"; then
  echo "$CONFIG_EXPORTS" >&2
  exit 1
fi
eval "$CONFIG_EXPORTS"

VAULT="$A5N_VAULT"
LOGDIR="$VAULT/.a5n-logs"
UNIT_PROMPT_FILE="${A5N_PROMPT_FILE:-$REPO/scripts/prompts/ingest-unit.md}"
# Wall clock per unit. There is no separate ceiling for the whole run: total
# time is already bounded by max_units * unit_timeout.
UNIT_TIMEOUT="${A5N_UNIT_TIMEOUT:-1800}"
CONDENSE_BYTES=$(( ${A5N_CONDENSE_KB:-2048} * 1024 ))

mkdir -p "$LOGDIR/condensed"
LOG="$LOGDIR/$(date +%F).log"
LOCK="$LOGDIR/.lock"
OUT="$LOGDIR/.last-unit-stdout"
QTSV="$LOGDIR/.queue.tsv"
WATCHDOG_FLAG="$LOGDIR/.watchdog-fired"

log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

# Silent failure is the known trap in unattended runs. Real failures must be
# visible.
notify_fail() {
  log "FAILED: $1"
  a5n_desktop_notify "A5N ingest" "$1"
}

# Not a failure yet, so no FAILED line: the workers run on the CLI's own
# sign-in, and it ends on a fixed date (signin-check.py).
warn_signin() {
  local msg
  msg="$(python3 "$SCRIPT_DIR/signin-check.py" 2>> "$LOG")"
  [ -n "$msg" ] || return 0
  log "WARNING: $msg"
  a5n_desktop_notify "A5N sign-in" "$msg"
}

# Shared with the other drivers: the notification itself and the
# interrupted unit flag.
source "$SCRIPT_DIR/lib/common.sh"

# Keeps the vault in step with other machines; every call is a no-op while
# [sync] is off.
source "$SCRIPT_DIR/lib/sync.sh"

# Undo a failed unit's leftovers. The unit started on a clean tree and its
# siblings were committed immediately, so the scope is AT MOST one unit. The
# old "wipe a finished day" risk is structurally gone. (.a5n-logs is
# gitignored, clean -fd does not touch logs or condensed skeletons.)
rollback_unit() {
  git reset --hard --quiet >> "$LOG" 2>&1
  git clean -fd --quiet >> "$LOG" 2>&1
}

# Launch one headless worker in the background, pid in AGENT_PID. The engine
# comes from config.ini [runner]; both drivers dispatch the same way.
start_worker() {
  local effort=()
  if [ "$A5N_RUNNER_ENGINE" = "codex" ]; then
    # codex exec has no per-tool disallow list; the prompt rules plus the
    # mechanical artifact verification carry that weight instead.
    # workspace-write confines writes to the cwd, which is the vault.
    [ -n "$A5N_RUNNER_EFFORT" ] && effort=(-c "model_reasoning_effort=$A5N_RUNNER_EFFORT")
    "$A5N_RUNNER_BIN" exec \
      --sandbox workspace-write \
      --skip-git-repo-check \
      -m "$A5N_RUNNER_MODEL" \
      "${effort[@]}" \
      "$1" > "$OUT" 2>&1 < /dev/null &
  else
    [ -n "$A5N_RUNNER_EFFORT" ] && effort=(--effort "$A5N_RUNNER_EFFORT")
    "$A5N_RUNNER_BIN" -p "$1" \
      --model "$A5N_RUNNER_MODEL" \
      "${effort[@]}" \
      --permission-mode acceptEdits \
      --max-turns "$A5N_MAX_TURNS" \
      --disallowedTools "Agent" "Task" "ScheduleWakeup" "Workflow" "Bash(git commit:*)" "Bash(git push:*)" \
      > "$OUT" 2>&1 < /dev/null &
  fi
  AGENT_PID=$!
}

if [ ! -d "$VAULT/.git" ]; then
  echo "vault is not a git repository: $VAULT" >&2
  echo "run scripts/setup.sh first" >&2
  exit 1
fi

# If the script dies early the watchdog subshell must not outlive it, or it
# would later try to kill a pid that no longer belongs to us.
cleanup() {
  sync_lock_release
  lock_release
  [ -n "${WATCHDOG_PID:-}" ] && kill "$WATCHDOG_PID" 2>/dev/null
  return 0
}
trap cleanup EXIT
# A stop from the service manager (systemctl stop, launchctl bootout, a
# shutdown) arrives as TERM, and zsh skips the EXIT trap when a signal it
# does not trap ends it: the remote lock stayed on the remote and the
# other machine treated it as busy for two hours. Exiting from a trap
# runs cleanup. INT and HUP are the same stop for a run started by hand.
# The worker is stopped first: started with & by a non-interactive shell
# it ignores INT, and a kill of the driver alone never reaches it, so the
# released locks would otherwise sit next to a worker still writing.
stop_worker() { [ -n "${AGENT_PID:-}" ] && kill -TERM "$AGENT_PID" 2>/dev/null; }
trap 'stop_worker; exit 143' TERM
trap 'stop_worker; exit 130' INT
trap 'stop_worker; exit 129' HUP

# The lock the three jobs share; lib/common.sh has its rules and the reason
# for the wait. When the wait runs out the day is skipped as it always was,
# in the log only: the next ingest comes tomorrow.
if ! lock_wait ingest; then
  log "lock held by pid ${LOCK_PID:-?} (${LOCK_AGE}s) after a ${LOCK_WAIT}s wait, run skipped"
  exit 0
fi

# A unit whose driver still runs, one that lost its lock: stop before any
# check below can end this run, since that exit would remove the lock where
# it has to go back to that driver (lib/common.sh, unit_driver_runs).
unit_driver_runs && exit 0

cd "$VAULT" || exit 1

if [ ! -s "$UNIT_PROMPT_FILE" ]; then
  notify_fail "unit prompt missing or empty ($UNIT_PROMPT_FILE), run cancelled"
  exit 1
fi

# Before anything writes: with sync, A5N's own interrupted rebase is undone
# and a user's unfinished git operation or another branch stops the run;
# then a unit a killed run left half written goes to the stash, so the
# commit below cannot sweep it in as manual edits. A unit whose driver still
# runs stops this run instead, the way a lock held too long skips it.
sync_recover || exit 0
recover_interrupted_unit
case $? in
  1) exit 1 ;;
  2) exit 0 ;;
esac

# Hand written vault edits should not be mixed into ingest commits. Commit
# them separately under an honest message.
commit_manual_changes ingest

# With sync: pull, download the other machine's raw files, try the remote
# lock. Capture below runs whatever this finds; it is the only step with a
# deadline. A vault that changed under the wait for the remote, a rebase by
# hand or another branch, stops the run untouched.
sync_begin ingest yes yes || exit 0

# ---- Layer 1: capture (deterministic) --------------------------------------
log "layer 1: capture started"
if ! python3 "$SCRIPT_DIR/ingest-discover.py" capture >> "$LOG" 2>&1; then
  # A capture failure is a data risk (the transcript deletion clock is
  # ticking), so it is loud.
  notify_fail "capture layer failed, see .a5n-logs/$(date +%F).log"
  exit 1
fi
if [ -n "$(git status --porcelain)" ]; then
  git add -A >> "$LOG" 2>&1
  git commit -m "chore: raw capture $(date +%F)" >> "$LOG" 2>&1
  log "raw capture committed"
fi

# Raw files up, then the commits out, lock or no lock: none of this can race
# the other machine's workers.
sync_publish

# Asked here, after capture and the waits for the remote: the one time
# critical step is not held up, and a run caught up at boot asks once
# somebody can see the answer. Before the queue, so an empty day asks too.
warn_signin

# ---- Layer 2: one worker per unit ------------------------------------------
# The queue step is checked like capture: an ignored crash here would print
# "healthy day" forever while unprocessed raws pile up in silence.
build_queue() {
  if ! python3 "$SCRIPT_DIR/ingest-discover.py" queue > "$QTSV" 2>> "$LOG"; then
    notify_fail "queue step failed, see .a5n-logs/$(date +%F).log"
    exit 1
  fi
}
build_queue
if [ ! -s "$QTSV" ]; then
  log "queue empty, model never invoked, healthy day"
  exit 0
fi
# Workers only run in step with the remote and, with the lock on, while
# holding it. A lock that arrives after a wait means the other machine may
# have processed some of these units meanwhile, so the queue is rebuilt. A
# vault that changed under that wait, a rebase by hand or another branch,
# stops the run untouched.
sync_ready_for_workers || exit 0
if [ "$SYNC_REQUEUE" = 1 ]; then
  build_queue
  if [ ! -s "$QTSV" ]; then
    log "queue empty after the other machine's run, healthy day"
    exit 0
  fi
fi

OK=0; FAIL=0; CONSEC_ERR=0
while IFS=$'\t' read -r PROJ SID RAWP SIZE SDATE; do
  [ -z "${PROJ:-}" ] && continue
  log "unit started: $PROJ/$SID (${SIZE}B, $SDATE)"

  READP="$RAWP"
  if [ "$SIZE" -gt "$CONDENSE_BYTES" ]; then
    READP="$LOGDIR/condensed/$SID.txt"
    if ! python3 "$SCRIPT_DIR/condense-transcript.py" "$RAWP" "$READP" >> "$LOG" 2>&1; then
      log "condense failed: $PROJ/$SID, unit skipped, retries tomorrow"
      FAIL=$((FAIL+1)); continue
    fi
  fi

  PROMPT="$(python3 - "$UNIT_PROMPT_FILE" "$PROJ" "$SID" "$RAWP" "$READP" "$SDATE" "$A5N_LANGUAGE" "$A5N_PRIVACY_MASK" <<'PYEOF'
import re, sys
t = open(sys.argv[1], encoding="utf-8").read()
for k, v in zip(("__PROJECT__", "__SESSION_ID__", "__RAW__", "__READ__",
                 "__DATE__", "__LANGUAGE__"), sys.argv[2:8]):
    t = t.replace(k, v)
# the personal data rule is there only when [privacy] masks
keep = sys.argv[8] == "yes"
t = re.sub(r"<<PRIVACY\n(.*?)PRIVACY>>\n",
           lambda m: m.group(1) if keep else "", t, flags=re.S)
sys.stdout.write(t)
PYEOF
)"

  # At most two attempts per unit: when a verification rejection names a
  # fixable cause (a missing id trace, an out of schema path), the second
  # attempt carries the reasons in its prompt, so model compliance variance
  # closes within the run instead of the queue chewing on the same unit for
  # days. Observed: of five same shaped units, two passed first try and
  # three had skipped the full id trace.
  # From here until the commit or rollback below, a kill leaves pages behind.
  UNIT_BASE="$(git rev-parse HEAD)"
  unit_begin "ingest $PROJ/${SID:0:8}"
  UNIT_DONE=""; VREASON=""
  for ATTEMPT in 1 2; do
    FULL_PROMPT="$PROMPT"
    if [ "$ATTEMPT" -eq 2 ]; then
      FULL_PROMPT="$PROMPT

YOUR PREVIOUS ATTEMPT WAS REJECTED BY VERIFICATION AND ROLLED BACK. The
rejection reasons:
$VREASON

Fix these: write the missing trace or file (write the session id IN FULL),
leave no out of schema path. Every other rule still applies."
      log "attempt 2 (rejection reasons added to the prompt): $PROJ/$SID"
    fi

    # One synchronous worker. stdin from /dev/null so the worker cannot eat
    # the while-read loop's queue.
    rm -f "$WATCHDOG_FLAG"
    start_worker "$FULL_PROMPT"
    # If TERM is swallowed, wait never returns. Thirty second grace, then KILL.
    # The sleeps run as background children under a TERM trap: killing the
    # subshell alone would orphan an external sleep, and that orphan holds
    # stdout open, so anything piping this script's output (setup backfill
    # through tee, for one) hangs until the unit ceiling expires.
    (
      trap 'kill $! 2>/dev/null; exit 0' TERM
      sleep "$UNIT_TIMEOUT" & wait $!
      kill -TERM "$AGENT_PID" 2>/dev/null || exit 0
      touch "$WATCHDOG_FLAG"
      sleep 30 & wait $!
      kill -KILL "$AGENT_PID" 2>/dev/null
    ) &
    WATCHDOG_PID=$!
    wait "$AGENT_PID"; AGENT_EXIT=$?
    # Reaped, and a reaped pid can be reused: the stop trap must not
    # signal it.
    AGENT_PID=""
    kill "$WATCHDOG_PID" 2>/dev/null; WATCHDOG_PID=""
    cat "$OUT" >> "$LOG"

    if [ "$AGENT_EXIT" -ne 0 ]; then
      # Infrastructure failure (timeout or API), no in run retry, tomorrow.
      if [ -e "$WATCHDOG_FLAG" ]; then
        log "unit cut at the ${UNIT_TIMEOUT}s ceiling: $PROJ/$SID, rolled back, retries tomorrow"
      else
        log "agent exit=$AGENT_EXIT: $PROJ/$SID, rolled back"
        CONSEC_ERR=$((CONSEC_ERR+1))
      fi
      rollback_unit
      break
    fi
    CONSEC_ERR=0

    # The prompt tells the worker to mask personal data; this makes it so
    # whatever the model did, before anything is verified or committed.
    # The log gets counts and paths only, never a value. A masking failure
    # rolls the unit back like a failed worker: committing pages that were
    # meant to be masked and are not is the one outcome this step exists
    # to prevent.
    if ! python3 "$SCRIPT_DIR/privacy.py" fix --changed >> "$LOG" 2>&1; then
      log "personal data masking failed: $PROJ/$SID, rolled back, retries tomorrow"
      rollback_unit
      break
    fi

    VREASON="$(python3 "$SCRIPT_DIR/ingest-verify.py" "$PROJ" "$SID" 2>&1)"
    VEXIT=$?
    echo "$VREASON" >> "$LOG"
    if [ "$VEXIT" -eq 0 ]; then
      git add -A >> "$LOG" 2>&1
      if git commit -m "chore: ingest($PROJ) ${SID:0:8} $SDATE" >> "$LOG" 2>&1; then
        UNIT_DONE=1; log "unit done and committed: $PROJ/$SID (attempt $ATTEMPT)"
      else
        notify_fail "git commit failed ($PROJ/$SID), run stopped, look by hand"
        exit 1
      fi
      break
    fi
    log "verification REJECTED (attempt $ATTEMPT): $PROJ/$SID, rolled back"
    rollback_unit
  done
  unit_end

  # With sync the commit leaves at once. A conflict drops it (the unit stays
  # queued); an unreachable remote keeps it and stops layer 2.
  PUSH_RC=0
  if [ -n "$UNIT_DONE" ]; then
    sync_push_unit "$UNIT_BASE"
    PUSH_RC=$?
    [ "$PUSH_RC" -eq 2 ] && UNIT_DONE=""
  fi

  if [ -n "$UNIT_DONE" ]; then
    OK=$((OK+1))
  else
    FAIL=$((FAIL+1))
    if [ "$CONSEC_ERR" -ge 2 ]; then
      notify_fail "agent failed $CONSEC_ERR times in a row (API or auth?), run stopped, queue waits for tomorrow"
      break
    fi
  fi
  [ "$PUSH_RC" -eq 1 ] && break
  lock_touch
  # The remote lock's twin of the touch above. A lock lost to another
  # machine stops layer 2.
  sync_lock_refresh || break
done < "$QTSV"

log "run finished: $OK done, $FAIL failed"
if [ "$FAIL" -gt 0 ]; then
  notify_fail "$FAIL units unprocessed ($OK done), still queued, they retry tomorrow automatically"
fi
exit 0
