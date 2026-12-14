#!/usr/bin/env python3
# Every kernel of a .metal file through pear-metal-helper (PMW_LIBRARY_SOURCE, PMW_FUNCTION_NEW, PMW_COMPUTE_PSO_NEW): runs on FreeBSD without the Mac stack.
#   probe.py SOCKET FILE.metal
import socket, struct, sys

s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])


def recv(n):
    b = b""
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c:
            sys.exit("probe: the helper closed the connection")
        b += c
    return b


seq = 0


def request(op, body):
    global seq
    seq += 1
    s.sendall(struct.pack("<IIQ", op, len(body), seq) + body)
    status, length, _ = struct.unpack("<IIQ", recv(16))
    return status, recv(length)


request(1, struct.pack("<I", 1))
status, a = request(23, struct.pack("<III", 0, 0, 0) + open(sys.argv[2], "rb").read())
if status:
    sys.exit("probe: compile: " + a.decode(errors="replace"))
library, warnings = struct.unpack_from("<QI", a)
names = [n.decode() for n in a[12 + warnings :].split(b"\0") if n]
bad = 0
for name in names:
    status, f = request(21, struct.pack("<Q", library) + name.encode() + b"\0")
    if not status:
        status, f = request(30, f[:8])
    if status:
        bad += 1
    print(name, "FAIL " + f.decode(errors="replace")[:400] if status else "ok")
print("probe: %d kernels, %d failed" % (len(names), bad))
sys.exit(1 if bad or not names else 0)
