#!/usr/bin/env python3
"""Type on a QEMU guest's keyboard and take screenshots, over its QMP socket.

    qmp.py SOCKET key ret            one key (or several, one after another)
    qmp.py SOCKET type TEXT          lower-case letters, digits and '-'
    qmp.py SOCKET shot FILE.png
"""
import json
import socket
import sys
import time


def main():
    path, action, *args = sys.argv[1:]
    sock = socket.socket(socket.AF_UNIX)
    sock.settimeout(20)
    sock.connect(path)
    stream = sock.makefile("rw")
    stream.readline()  # the greeting

    def command(name, **arguments):
        stream.write(json.dumps({"execute": name, "arguments": arguments}) + "\n")
        stream.flush()
        while True:  # events come in between
            reply = json.loads(stream.readline())
            if "error" in reply:
                raise SystemExit(f"{name}: {reply['error']['desc']}")
            if "return" in reply:
                return

    command("qmp_capabilities")
    if action == "shot":
        command("screendump", filename=args[0], format="png")
        return
    keys = args if action == "key" else ["minus" if c == "-" else c for c in args[0]]
    for key in keys:
        command("send-key", keys=[{"type": "qcode", "data": key}])
        time.sleep(0.15)


if __name__ == "__main__":
    main()
