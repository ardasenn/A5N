#!/usr/bin/env python3
"""Say ahead of time that the sign-in the workers run on is ending.

Prints one line when the user has to run `claude auth login`, nothing
otherwise. A CLI that cannot answer is not a failure and exits 0, the run must
go on; a missing or broken config exits 1, like every entry point.

A claude.ai sign-in has a fixed end date that refreshing does not move. Once
it passes, every worker fails and the queue grows, and the first sign used to
be the failure of that run. The CLI warns too, but only inside the output of a
headless worker, which nobody reads.

Usage: python3 scripts/signin-check.py
"""
import datetime
import json
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from config import ConfigError, load, resolve_runner_bin  # noqa: E402

# The CLI itself says a sign-in can end up to this many days before the date it
# reports (claude 2.1.334), so the days to warn are counted from that earlier
# day. A5N's own timing, not the machine's, so not in config.ini.
SLACK_DAYS = 3
WARN_DAYS = 7
ANSWER_TIMEOUT = 30

RENEW = "run: claude auth login"


def auth_status(binary):
    """The CLI's answer as a dict, None when it gave none."""
    try:
        done = subprocess.run(
            [binary, "auth", "status"], stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=ANSWER_TIMEOUT)
        # signed out may exit nonzero and still answer, so no check on the
        # exit status
        answer = json.loads(done.stdout.decode("utf-8", "replace"))
    except (OSError, subprocess.TimeoutExpired, ValueError):
        return None
    return answer if isinstance(answer, dict) else None


def message(answer, now):
    """The line to show for this answer, "" when there is nothing to say."""
    if answer.get("loggedIn") is False:
        return f"the claude CLI is signed out, no worker can run; {RENEW}"
    # absent with an API key or a long lived token: nothing to count down
    stamp = answer.get("loginExpiresAt")
    if not isinstance(stamp, str):
        return ""
    try:
        end = datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
        left = end - now
    except (ValueError, TypeError):
        return ""
    if left >= datetime.timedelta(days=SLACK_DAYS + WARN_DAYS):
        return ""
    earliest = end - datetime.timedelta(days=SLACK_DAYS)
    day = "%Y-%m-%d"
    if now < earliest:
        return (f"the claude sign-in ends between "
                f"{earliest.astimezone():{day}} and "
                f"{end.astimezone():{day}}; {RENEW}")
    return (f"the claude sign-in can end at any moment "
            f"(end date {end.astimezone():{day}}); {RENEW}")


def main():
    try:
        cfg = load()
        if cfg["runner"]["engine"] != "claude":
            return 0
        binary = resolve_runner_bin(cfg)
    except ConfigError as exc:
        print(exc, file=sys.stderr)
        return 1
    answer = auth_status(binary)
    if answer is None:
        print(f"sign-in check skipped: no answer from {binary} auth status",
              file=sys.stderr)
        return 0
    line = message(answer, datetime.datetime.now(datetime.timezone.utc))
    if line:
        print(line)
    elif (answer.get("authMethod") == "claude.ai"
          and "loginExpiresAt" not in answer):
        # claude 2.1.292 has no such field. Only being signed out can be told
        # there, and silence would read as weeks left.
        print("sign-in check: this claude CLI reports no end date, "
              "run: claude update, to be warned ahead", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
