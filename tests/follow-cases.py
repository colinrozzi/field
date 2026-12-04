"""The cases of tests/test-follow (args: theater-repl, port, keys session, nodes a b c d, the bad
remote's port, the temp dir). Exit 1 if any fails."""
import hashlib
import os
import socket
import subprocess
import sys
import threading
import time

TR, PORT, KEYS, NA, NB, NC, ND, FK, TMP = sys.argv[1:]
bad = []


def check(name, cond, info=""):
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else f"  ({info})"))
    if not cond:
        bad.append(name)


def ev(form):
    return subprocess.run([TR, "-p", PORT, "eval", KEYS, form], capture_output=True, text=True).stdout.strip().strip('"')


W = ev('(match (key-new "w") ((ok p) p) ((err e) e))')


def make(scope, body):
    """-> (id, event file) for a signed event"""
    text = f"field 1\nauthor {W}\nscope {scope}\nkind x.note\ntime {int(time.time() * 1000)}\nbody {len(body.encode())}\n{body}"
    eid = hashlib.sha256(text.encode()).hexdigest()
    sig = ev(f'(match (sign "w" "{eid}") ((ok v) v) ((err e) e))')
    return eid, f"sig {sig}\n{text}"


def admit(node, scope, body):
    eid, f = make(scope, body)
    sig, text = f.split("\n", 1)
    c = socket.create_connection(("127.0.0.1", int(node)), timeout=30)
    c.sendall(f"admit {sig[4:]} {len(text.encode())}\n".encode() + text.encode())
    r = c.recv(200)
    c.close()
    assert r.startswith(b"ok"), r
    return eid


def has(node, eid):
    c = socket.create_connection(("127.0.0.1", int(node)), timeout=10)
    c.sendall(f"get {eid}\n".encode())
    r = c.recv(8)
    c.close()
    return r.startswith(b"ok")


def until(cond, secs=30):
    end = time.time() + secs
    while time.time() < end:
        if cond():
            return True
        time.sleep(0.5)
    return False


# the bad remote: one sub, then a frame whose file doesn't hash to its id, one over MAX-EVENT, a
# good one, and an `at`; it then holds the connection open
good_id, good_file = make("x/good", "after the bad ones")
wrong_id, wrong_file = make("x/wrong", "real"), None
_, other = make("x/other", "a different event")
AT = "ab" * 32


def bad_remote():
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", int(FK)))
    s.listen()
    c, _ = s.accept()
    c.recv(300)
    out = b"ok 0\n"
    out += f"ev {wrong_id[0]} x/wrong x.note {len(other.encode())}\n".encode() + other.encode()
    big = b"z" * 30000
    out += f"ev {'cd' * 32} x/big x.note {len(big)}\n".encode() + big
    out += f"ev {good_id} x/good x.note {len(good_file.encode())}\n".encode() + good_file.encode()
    out += f"at {AT}\n".encode()
    c.sendall(out)
    time.sleep(40)


threading.Thread(target=bad_remote, daemon=True).start()

# a line: a -> c and c -> a
ea = admit(NA, "x/from-a", "written at a")
check("an event written at a reaches c", until(lambda: has(NC, ea)), "not at c in 30 s")
ec = admit(NC, "x/from-c", "written at c")
check("an event written at c reaches a", until(lambda: has(NA, ec)), "not at a in 30 s")
pa = admit(NA, "private/a", "stays at a")
ea2 = admit(NA, "x/after-private", "after the private one")
until(lambda: has(NC, ea2))
check("private/ never crosses", not has(NB, pa) and not has(NC, pa), "private/a reached b or c")

# the bad remote
check("the good frame after bad ones is admitted", until(lambda: has(ND, good_id)), "not at d")
ref = os.path.join(TMP, "root", "p-dk", "peers", "dk.refused")
txt = open(ref).read() if os.path.exists(ref) else ""
check("a frame whose file doesn't hash to its id is refused", "doesn't hash" in txt, txt[:300])
check("a frame over MAX-EVENT is refused", "over MAX-EVENT" in txt, txt[:300])
cur = os.path.join(TMP, "root", "p-dk", "peers", "dk")
check("the cursor follows the at", os.path.exists(cur) and open(cur).read() == AT, open(cur).read() if os.path.exists(cur) else "none")

sys.exit(1 if bad else 0)
