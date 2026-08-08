#!/usr/bin/env python3
"""Minimal stdlib HTTP client for the agent-comms test harness.

Usage: httpreq.py <METHOD> <url> [--header 'Name: value']... [--data '<body>']

Prints the response status code on the first line, then the raw body.
HTTP error statuses (4xx/5xx) are printed the same way and exit 0 — the
harness asserts on the code. Only transport failures (connection refused,
timeout) exit nonzero with a message on stderr.

Exists so scenarios never need curl (whose invocations other scenarios
shim/record) and never pipe anything. Loopback-only by construction of
the tests. Python 3 stdlib only. Timeout: 5 seconds.
"""
import sys
import urllib.error
import urllib.request


def main():
    args = sys.argv[1:]
    if len(args) < 2:
        sys.stderr.write("usage: httpreq.py <METHOD> <url> [--header 'K: V']... [--data BODY]\n")
        return 2
    method, url = args[0].upper(), args[1]
    headers = {}
    data = None
    i = 2
    while i < len(args):
        if args[i] == "--header" and i + 1 < len(args):
            name, _, value = args[i + 1].partition(":")
            headers[name.strip()] = value.strip()
            i += 2
        elif args[i] == "--data" and i + 1 < len(args):
            data = args[i + 1].encode("utf-8")
            headers.setdefault("Content-Type", "application/json")
            i += 2
        else:
            sys.stderr.write("httpreq: unknown argument %r\n" % args[i])
            return 2

    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        resp = urllib.request.urlopen(req, timeout=5)
        code, body = resp.getcode(), resp.read()
    except urllib.error.HTTPError as e:
        code, body = e.code, e.read()
    except Exception as e:  # refused / timeout / DNS — transport level
        sys.stderr.write("httpreq: transport failure: %s\n" % e)
        return 1
    sys.stdout.write("%d\n" % code)
    sys.stdout.write(body.decode("utf-8", "replace"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
