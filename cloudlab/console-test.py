#!/usr/bin/env python3
"""Check that a serial console passes data in both directions without loss.

Log in on the console as root, leave the shell open, and close the client. Then:
  ./console-test.py ssh -tt -e none <user>@<host> console <node id>
"""
import os, re, select, subprocess, sys, time

p = subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
buf = b""


def send(data):
    while data:
        data = data[p.stdin.write(data):]


def wait(pattern, idle):
    """Return the match. Give up after `idle` seconds with no new data."""
    global buf
    while not (m := re.search(pattern, buf, re.S)):
        if not select.select([p.stdout], [], [], idle)[0]:
            return None
        d = os.read(p.stdout.fileno(), 65536)
        if not d:
            return None
        buf += d
    buf = buf[m.end():]
    return m


def fail(msg):
    print(msg, "Last output:", buf[-300:], sep="\n")
    p.kill()
    sys.exit(2)


# The quotes keep the marker out of the echo of the command itself.
time.sleep(5)
send(b"\r")
time.sleep(1)
send(b"stty -echo; echo RE''ADY; cat > /tmp/ct\r")
if not wait(rb"READY", 15):
    fail("No shell on the console.")
time.sleep(1)

# 200 lines of 500 characters: longer than a mutilate command.
sent = b"".join(b"%04d%s\n" % (i, os.urandom(248).hex().encode()) for i in range(200))
t = time.time()
send(sent.replace(b"\n", b"\r") + b"\x04")
time.sleep(1)
send(b"stty echo; echo SU''M $(sha256sum < /tmp/ct) LEN $(wc -c < /tmp/ct).\r")
m = wait(rb"SUM (\w+)\s+-\s+LEN (\d+)\.", 60)
if not m:
    fail("No checksum from the node: input lost, or the shell is stuck.")
import hashlib
in_ok = m[1].decode() == hashlib.sha256(sent).hexdigest()
print(f"to node:   {'OK' if in_ok else 'CORRUPT'}, sent {len(sent)} bytes, "
      f"got {int(m[2])}, {time.time() - t:.0f} s")

t = time.time()
send(b"echo BEG''IN; seq 1 20000; echo EN''D\r")
m = wait(rb"BEGIN\r*\n(.*?)END", 20)
if not m:
    fail("No end marker from the node: output lost.")
want = b"".join(b"%d\n" % i for i in range(1, 20001))
got = m[1].replace(b"\r", b"")
out_ok = got == want
print(f"from node: {'OK' if out_ok else 'CORRUPT'}, sent {len(want)} bytes, "
      f"got {len(got)}, {time.time() - t:.0f} s")
if not out_ok:
    # A system message on the console adds text here. That is not a fault of the link.
    i = len(os.path.commonprefix([got, want]))
    print(f"first difference at byte {i}:\n  want {want[i-12:i+80]}\n  got  {got[i-12:i+80]}")
p.kill()
sys.exit(not (in_ok and out_ok))
