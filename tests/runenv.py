#!/usr/bin/env python3
"""Start a command the way a systemd unit would: a clean environment built only
from EnvironmentFile= files (systemd's quoting rules), plus Environment= pairs.

runenv.py [-e K=V ...] FILE [FILE ...] -- COMMAND ...
"""
import os, sys

def parse(path):
    env = {}
    for raw in open(path, encoding="utf-8"):
        line = raw.strip()
        if not line or line[0] in "#;" or "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] == '"':
            out, i, body = [], 0, value[1:-1]
            while i < len(body):
                c = body[i]
                if c == "\\" and i + 1 < len(body):
                    nxt = body[i + 1]
                    out.append({"n": "\n", "t": "\t"}.get(nxt, nxt))
                    i += 2
                    continue
                out.append(c)
                i += 1
            value = "".join(out)
        elif len(value) >= 2 and value[0] == value[-1] == "'":
            value = value[1:-1]
        env[key] = value
    return env

args = sys.argv[1:]
env = {"PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"}
extra = {}
while args and args[0] == "-e":
    k, v = args[1].split("=", 1)
    extra[k] = v
    args = args[2:]
split = args.index("--")
for f in args[:split]:
    env.update(parse(f))
env.update(extra)
cmd = args[split + 1:]
os.execvpe(cmd[0], cmd, env)
