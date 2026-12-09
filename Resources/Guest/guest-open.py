#!/usr/bin/python3
"""xdg-open for the CLI: send a login URL only to the in-guest browser."""

import json
import socket
import sys

if len(sys.argv) != 2 or len(sys.argv[1]) > 8192:
    sys.exit("请从 Claude Code 发起授权。")
try:
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(15)
        client.connect("/run/workbench-browser/open.sock")
        client.sendall(json.dumps({"url": sys.argv[1]}).encode() + b"\n")
        reply = json.loads(client.makefile("rb").readline(4096))
        if not reply.get("ok"):
            sys.exit(reply.get("error", "客机浏览器未就绪。"))
except (OSError, ValueError):
    sys.exit("客机授权浏览器未就绪，请先配置沙盒代理。")
