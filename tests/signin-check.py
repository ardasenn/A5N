#!/usr/bin/env python3
"""Tests for signin-check.py: warning before the workers' sign-in ends.

The gap this closes: a claude.ai sign-in ends on a fixed date, and the first
anyone heard of it was a failed run with its units left in the queue.

Everything happens in a temporary directory: a scratch config.ini (passed
through A5N_CONFIG) whose runner is a small script that answers `auth status`
from a file. No real CLI, vault or sign-in is touched. Runs on macOS and
Linux, needs only python3.

Usage: python3 tests/signin-check.py
"""
import datetime
import json
import os
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHECK = os.path.join(REPO, "scripts", "signin-check.py")

FAILS = []


def check(cond, what):
    print(("ok    " if cond else "FAIL  ") + what)
    if not cond:
        FAILS.append(what)


def run(answer, engine="claude", binary=None):
    """(stdout, exit status, what the runner was asked, stderr)."""
    with tempfile.TemporaryDirectory() as root:
        reply = os.path.join(root, "answer")
        called = os.path.join(root, "called")
        runner = os.path.join(root, "runner")
        with open(reply, "w", encoding="utf-8") as f:
            f.write(answer)
        with open(runner, "w", encoding="utf-8") as f:
            f.write(f'#!/bin/sh\necho "$*" > "{called}"\ncat "{reply}"\n')
        os.chmod(runner, 0o755)
        config = os.path.join(root, "config.ini")
        with open(config, "w", encoding="utf-8") as f:
            f.write(f"[vault]\npath = {root}/vault\n[runner]\n"
                    f"engine = {engine}\nbin = {binary or runner}\n"
                    f"model = test\neffort =\n")
        done = subprocess.run(
            [sys.executable, CHECK], env=dict(os.environ, A5N_CONFIG=config),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        asked = ""
        if os.path.exists(called):
            with open(called, encoding="utf-8") as f:
                asked = f.read().strip()
        return done.stdout.strip(), done.returncode, asked, done.stderr


def ending_in(days):
    end = (datetime.datetime.now(datetime.timezone.utc)
           + datetime.timedelta(days=days))
    return json.dumps({"loggedIn": True, "loginExpiresAt":
                       end.strftime("%Y-%m-%dT%H:%M:%S.000Z")})


def main():
    out, rc, asked, err = run(ending_in(29))
    check(out == "" and rc == 0, "a sign-in with weeks left is quiet")
    check(asked == "auth status", "the runner is asked for its auth status")
    check(err == "", "and nothing goes to the log")

    out, rc, _, err = run('{"loggedIn": true, "authMethod": "claude.ai"}')
    check(out == "" and rc == 0 and "claude update" in err,
          "a CLI that reports no end date is named in the log")

    check(run(ending_in(10.5))[0] == "", "quiet just outside the window")
    out = run(ending_in(9.5))[0]
    check("ends between" in out and "run: claude auth login" in out,
          "warns a week before the earliest day it can end")
    check("can end at any moment" in run(ending_in(2))[0],
          "past the earliest day it says any moment")
    check("can end at any moment" in run(ending_in(-1))[0],
          "a date already passed still warns")

    out, rc, _, _ = run('{"loggedIn": false}')
    check("signed out" in out and rc == 0, "signed out is said at once")

    check(run('{"loggedIn": true, "authMethod": "api_key"}')[0] == "",
          "no end date, nothing to say")
    check(run('{"loggedIn": true, "loginExpiresAt": null}')[0] == "",
          "a null end date, nothing to say")
    check(run('{"loggedIn": true, "loginExpiresAt": "soon"}')[:2] == ("", 0),
          "an unreadable date does not fail")
    for answer in ("", "not json", "[1]"):
        check(run(answer)[:2] == ("", 0), f"answer {answer!r} does not fail")
    check(run("", binary="/nonexistent/claude")[:2] == ("", 0),
          "a missing CLI does not fail")

    out, rc, asked, _ = run(ending_in(1), engine="codex")
    check(out == "" and rc == 0 and asked == "", "codex is never asked")

    done = subprocess.run(
        [sys.executable, CHECK],
        env=dict(os.environ, A5N_CONFIG="/nonexistent/config.ini"),
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    check(done.returncode == 1 and "config not found" in done.stderr,
          "no config fails and says so")

    if FAILS:
        print(f"\n{len(FAILS)} FAILED")
        return 1
    print("\nall passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
