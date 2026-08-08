#!/usr/bin/env python3
"""Timeout-guarded command runner for the agent-comms test harness.

Usage: runner.py <timeout-seconds> <stdin-file|-> <out-prefix> <cmd> [args...]

Runs <cmd> with stdin from <stdin-file> ('-' means /dev/null), capturing
stdout to <out-prefix>.out, stderr to <out-prefix>.err, and the command's
wall time in milliseconds to <out-prefix>.ms (measured tightly around the
child process, so hook-latency assertions are accurate).

Exits with the child's exit code. If the child exceeds the timeout its
whole process group is killed and the exit code is 124 — the harness turns
that into a clean per-scenario FAIL instead of hanging. Python stdlib only.
"""
import os
import signal
import subprocess
import sys
import time


def main():
    timeout = float(sys.argv[1])
    stdin_path = sys.argv[2]
    prefix = sys.argv[3]
    cmd = sys.argv[4:]

    if stdin_path == "-":
        stdin = subprocess.DEVNULL
    else:
        stdin = open(stdin_path, "rb")

    out = open(prefix + ".out", "wb")
    err = open(prefix + ".err", "wb")

    t0 = time.time()
    try:
        proc = subprocess.Popen(
            cmd, stdin=stdin, stdout=out, stderr=err, start_new_session=True
        )
    except FileNotFoundError:
        _write_ms(prefix, t0)
        sys.stderr.write("runner: command not found: %s\n" % cmd[0])
        sys.exit(127)

    try:
        rc = proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
        proc.wait()
        _write_ms(prefix, t0)
        sys.exit(124)

    _write_ms(prefix, t0)
    if rc < 0:
        rc = 128 + (-rc)
    sys.exit(rc)


def _write_ms(prefix, t0):
    ms = int((time.time() - t0) * 1000)
    with open(prefix + ".ms", "w") as f:
        f.write(str(ms))


if __name__ == "__main__":
    main()
