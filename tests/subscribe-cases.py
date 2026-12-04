"""The cases of tests/test-subscribe, against a node that script started (args: theater-repl, its
port, a session for keys, the node's port, the temp dir). Exit 1 if any fails."""
import hashlib
import os
import socket
import subprocess
import sys
import time

TR, PORT, KEYS, NODE, TMP = sys.argv[1:]
bad = []


def check(name, cond, info=""):
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else f"  ({info})"))
    if not cond:
        bad.append(name)


def ev(form):
    return subprocess.run([TR, "-p", PORT, "eval", KEYS, form], capture_output=True, text=True).stdout.strip().strip('"')


W = ev('(match (key-new "w") ((ok p) p) ((err e) e))')


def admit(scope, body):
    """sign and admit an event on a fresh connection -> (id, seconds the admit took)"""
    text = f"field 1\nauthor {W}\nscope {scope}\nkind x.note\ntime {int(time.time() * 1000)}\nbody {len(body.encode())}\n{body}"
    eid = hashlib.sha256(text.encode()).hexdigest()
    sig = ev(f'(match (sign "w" "{eid}") ((ok v) v) ((err e) e))')
    t0 = time.time()
    c = socket.create_connection(("127.0.0.1", int(NODE)), timeout=30)
    c.sendall(f"admit {sig} {len(text.encode())}\n".encode() + text.encode())
    r = c.recv(200)
    c.close()
    assert r.startswith(b"ok"), r
    return eid, time.time() - t0


class Sub:
    """a subscription: sends sub, then parses what arrives into ids and `at` positions"""

    def __init__(self, after="-", prefixes="-", read=True):
        self.c = socket.create_connection(("127.0.0.1", int(NODE)), timeout=10)
        self.c.sendall(f"sub {after} {prefixes}\n".encode())
        self.buf = b""
        self.ids, self.scopes, self.ats, self.head = [], [], [], None
        if read:
            self.read(3)

    def read(self, secs):
        end = time.time() + secs
        self.c.settimeout(0.5)
        while time.time() < end:
            try:
                d = self.c.recv(65536)
            except socket.timeout:
                continue
            except OSError:
                break
            if not d:
                break
            self.buf += d
        self.parse()

    def parse(self):
        b = self.buf
        if self.head is None:
            j = b.find(b"\n")
            if j < 0:
                return
            self.head, b = b[:j].decode(), b[j + 1:]
        while True:
            j = b.find(b"\n")
            if j < 0:
                break
            w = b[:j].decode().split(" ")
            if w[0] == "at":
                self.ats.append(w[1])
                b = b[j + 1:]
            elif w[0] == "ev" and len(w) == 5:
                n = int(w[4])
                if len(b) < j + 1 + n:
                    break
                self.ids.append(w[1])
                self.scopes.append(w[2])
                b = b[j + 1 + n:]
            else:
                bad.append(f"a line that is neither ev nor at: {w}")
                b = b[j + 1:]
        self.buf = b

    def close(self):
        self.c.close()


def err_of(req):
    """send one request on a fresh connection -> the reply's first line"""
    c = socket.create_connection(("127.0.0.1", int(NODE)), timeout=10)
    c.sendall(req.encode())
    r = c.recv(300).decode()
    c.close()
    return r


# history, then live
a1, _ = admit("x/one", "first")
p1, _ = admit("private/x", "secret")
s = Sub()
check("sub - - answers ok 0", s.head == "ok 0", s.head)
check("it sends what the node holds", a1 in s.ids, s.ids)
check("an `at` follows the page", len(s.ats) >= 1, s.ats)
a2, _ = admit("x/two", "second")
b2, _ = admit("y/other", "elsewhere")
s.read(3)
check("each new admit arrives", a2 in s.ids and b2 in s.ids, s.ids)
check("private/ is never sent", p1 not in s.ids and not any(x.startswith("private/") for x in s.scopes), s.scopes)
last = s.ats[-1]
s.close()

# prefixes, and private/ asked for by name
f = Sub(prefixes="x/,private/")
check("prefixes filter", a1 in f.ids and a2 in f.ids and b2 not in f.ids, f.scopes)
check("a sub asking for private/ gets none of it", not any(x.startswith("private/") for x in f.scopes), f.scopes)
f.close()

# resume from the last at: nothing after it is missed
a3, _ = admit("x/three", "while away")
r = Sub(after=last)
check("resubscribing from the last `at` misses nothing", a3 in r.ids and a1 not in r.ids, r.ids)
r.close()
time.sleep(2)   # the closed forwarders free their slots

# slow and dead subscribers don't slow admits
base = [admit("x/base", "x" * 4000)[1] for _ in range(10)]
print(f"     (admits alone: slowest {max(base):.2f} s, mean {sum(base)/len(base):.2f} s)")
reader = Sub()
withr = [admit("x/base", "x" * 4000)[1] for _ in range(10)]
print(f"     (with a reading subscriber: slowest {max(withr):.2f} s, mean {sum(withr)/len(withr):.2f} s)")
reader.close()
time.sleep(2)
slow = Sub(read=False)        # never reads: its forwarder's writes back up, then time out
dead = Sub(read=False)
dead.c.close()
time.sleep(1)
times = [admit("x/load", "x" * 4000)[1] for _ in range(30)]
print(f"     (with slow and dead: {' '.join(f'{t:.1f}' for t in times)})")
check("admits stay quick with a slow and a dead subscriber", max(times) < 2.0, f"slowest {max(times):.2f} s")
slow.close()
time.sleep(12)   # past the 10 s write timeout: both forwarders have stopped

# bad requests
check("17 prefixes are refused", err_of("sub - " + ",".join(f"p{i}/" for i in range(17)) + "\n").startswith("err"))
check("a bad prefix is refused", err_of("sub - X/\n").startswith("err"))
check("an unknown cursor is refused", err_of("sub " + "ab" * 32 + " -\n").startswith("err"))
check("a cursor that isn't a seen event is refused", err_of(f"sub {a1} -\n").startswith("err"))

# the cap (3 here)
held = [Sub() for _ in range(3)]
fourth = err_of("sub - -\n")
check("the 4th sub is refused at a cap of 3", fourth.startswith("err") and "too many" in fourth, fourth)
for h in held:
    h.close()
admit("x/wake", "a wake: the closed subscribers' forwarders find them gone at their next write")
time.sleep(2)

# forwarder.wisp changed on disk is put back before the next spawn
code = os.path.join(TMP, "root", "field-forwarder", "forwarder.wisp")
want = open(code).read()
open(code, "w").write("; tampered\n")
t = Sub()
check("a tampered forwarder.wisp is replaced before the next spawn", open(code).read() == want and t.head == "ok 0", t.head)
t.close()

# the log: one line per stopped forwarder, fixed words only
log = open(os.path.join(TMP, "root", "field", "sub.log")).read()
words = {line.rsplit(": ", 1)[-1] for line in log.splitlines()}
check("each stopped forwarder logged with a fixed word", log and words <= {"timeout", "closed", "error", "start"}, words)

for b in bad:
    if b not in [x for x in bad if not x.startswith("a line")]:
        print("FAIL", b)
sys.exit(1 if bad else 0)
