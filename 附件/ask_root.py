#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
向 exploit 起的 TCP root shell 发命令。

用法：
    python ask_root.py                       # 默认查 id + caps + getenforce
    python ask_root.py "ls /data/data"       # 执行单条
    python ask_root.py "id" "getenforce"     # 执行多条

前置：
    adb forward tcp:9999 tcp:9999
    exploit 已经起了 root shell（日志里有 "root shell pid=... listening 127.0.0.1:9999"）

注意：
    adb server 重启后 forward 会丢，所以 forward 要和本脚本放在同一次执行里。
"""

import socket
import sys
import time

HOST = "127.0.0.1"
PORT = 9999
TIMEOUT = 10

DEFAULT_CMDS = [
    "id",
    "grep -E '^Cap(Inh|Prm|Eff|Bnd|Amb)' /proc/self/status",
    "getenforce",
]


def main():
    cmds = sys.argv[1:] or DEFAULT_CMDS

    try:
        s = socket.create_connection((HOST, PORT), TIMEOUT)
    except OSError as exc:
        print("[-] 连不上 %s:%d —— %s" % (HOST, PORT, exc))
        print("    检查：① exploit 是否起了 root shell ② 是否执行过 adb forward")
        return 1

    time.sleep(0.5)
    for c in cmds:
        s.sendall(('echo "### %s"; %s\n' % (c, c)).encode())
        time.sleep(0.4)

    time.sleep(1.5)
    s.settimeout(3)
    buf = b""
    try:
        while True:
            d = s.recv(65536)
            if not d:
                break
            buf += d
    except Exception:
        pass
    s.close()

    print(buf.decode("utf-8", "replace"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
