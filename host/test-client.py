#!/usr/bin/env python3
"""End-to-end check of a running display: python3 test-client.py :20  (run on the host, inside no particular desktop).
Rebuilds the exact pixels from the stream and compares them with a real screenshot."""
import json, os, struct, subprocess, sys, threading, time, zlib
here = os.path.dirname(os.path.realpath(__file__)); disp = sys.argv[1]
p = subprocess.Popen([here + "/desklink", "attach", disp], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
lock = threading.Lock(); got = {}; st = dict(size=(0, 0), canvas=b"", exact=set(), clip=None, vbytes=0, lbytes=0, pong=0, cursor=None, hello=None, audio=0)
def tx(t, b=b""):
    with lock: p.stdin.write(struct.pack(">I", len(b)) + t + b)
def need(n):
    b = b""
    while len(b) < n:
        c = p.stdout.read(n - len(b))
        if not c: raise EOFError
        b += c
    return b
def rx():
    try:
        while True:
            n, t = struct.unpack(">Ic", need(5)); b = need(n); got[t] = got.get(t, 0) + 1
            if t == b"S": st["size"] = struct.unpack(">HH", b); st["canvas"] = bytearray(st["size"][0] * st["size"][1] * 4); st["exact"] = set()
            elif t == b"H": st["hello"] = json.loads(b)
            elif t == b"V":
                seq, k = struct.unpack(">IH", b[:6]); st["vbytes"] += n
                for i in range(k):
                    x, y, w, h = struct.unpack(">4H", b[8 + i * 8:16 + i * 8])
                    for q in range(x // 64, (x + w + 63) // 64): st["exact"].discard((q, y // 64))
                tx(b"a", b[:4])
            elif t == b"L":
                seq, x, y, w, h = struct.unpack(">I4H", b[:12]); raw = zlib.decompress(b[12:]); W = st["size"][0]; st["lbytes"] += n
                for r in range(h): o = ((y + r) * W + x) * 4; st["canvas"][o:o + w * 4] = raw[r * w * 4:(r + 1) * w * 4]
                for q in range(x // 64, (x + w + 63) // 64): st["exact"].add((q, y // 64))
                tx(b"a", b[:4])
            elif t == b"T": st["clip"] = b
            elif t == b"Q": st["pong"] = time.time() - struct.unpack(">d", b)[0]
            elif t == b"C": st["cursor"] = struct.unpack(">4H", b[:8])
            elif t == b"A": st["audio"] += 1
    except (EOFError, ValueError): pass
threading.Thread(target=rx, daemon=True).start()
def until(f, s=10):
    e = time.time() + s
    while time.time() < e:
        if f(): return True
        time.sleep(0.02)
    return False
def full(): W, H = st["size"]; return W and len(st["exact"]) == -(-W // 64) * -(-H // 64)
ok = True
def check(name, c, extra=""):
    global ok; ok &= bool(c); print("PASS" if c else "FAIL", name, extra, flush=True)
t0 = time.time(); check("whole screen becomes exact", until(full, 15), f"{time.time()-t0:.2f}s video {st['vbytes']//1024} KB exact {st['lbytes']//1024} KB size {st['size']}")
print("     hello", st["hello"], "cursor", st["cursor"])
env = dict(os.environ, GDK_BACKEND="x11", DISPLAY=disp)
xauth = os.path.expanduser(f"~/.local/state/desklink/{disp[1:]}.xauth")
if os.path.exists(xauth): env["XAUTHORITY"] = xauth
def shot():
    W, H = st["size"]
    return subprocess.run(["ffmpeg", "-v", "error", "-f", "x11grab", "-draw_mouse", "0", "-video_size", f"{W}x{H}", "-i", disp, "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "bgra", "-"], env=env, capture_output=True).stdout
def same():
    a, b = shot(), bytes(st["canvas"]); return len(a) == len(b) and all(a[i::4] == b[i::4] for i in range(3))
check("canvas equals a real screenshot", until(lambda: full() and same(), 6))
if not ok:
    a, b, W = shot(), bytes(st["canvas"]), st["size"][0]
    d = [k // 4 for k in range(0, min(len(a), len(b)), 4) if a[k:k + 3] != b[k:k + 3]]
    print("     differs:", len(a), len(b), len(d), "pixels", (min(x % W for x in d), min(d) // W, max(x % W for x in d), max(d) // W) if d else "")
tx(b"q", struct.pack(">d", time.time())); check("ping", until(lambda: st["pong"], 3), f"{st['pong']*1000:.1f} ms")
if len(sys.argv) > 2:  # a virtual desktop that may be played with
    for W, H in ((1440, 900), (2752, 1152), (1511, 945), (1920, 1080)):
        tx(b"r", struct.pack(">HH", W, H)); check(f"resize {W}x{H}", until(lambda: st["size"] == (W, H) and full(), 10))
    time.sleep(1.5); check("exact after resizing", until(lambda: full() and same(), 6))
    text = "DeskLink ✓ سلام".encode(); tx(b"t", text); time.sleep(0.6)
    check("clipboard to remote", subprocess.run(["xclip", "-o", "-selection", "clipboard"], env=env, capture_output=True).stdout == text)
    big = os.urandom(600000).hex().encode(); subprocess.run(["xclip", "-i", "-selection", "clipboard"], env=env, input=big, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    check("1.2 MB clipboard from remote", until(lambda: st["clip"] == big, 8))
    f = "/tmp/desklink-typed"; open(f, "w").close()
    term = subprocess.Popen(["xterm" if subprocess.run(["which", "xterm"], capture_output=True).returncode == 0 else "xfce4-terminal", *(["--disable-server"] if subprocess.run(["which", "xterm"], capture_output=True).returncode else []), "-e", f"sh -c 'read a; echo \"$a\" > {f}'"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(5)
    for code, up in ((43, 1), (26, 0), (39, 0), (45, 0), (10, 0)):  # H e s k 1
        if up: tx(b"k", struct.pack(">HB", 50, 1))
        tx(b"k", struct.pack(">HB", code, 1)); tx(b"k", struct.pack(">HB", code, 0))
        if up: tx(b"k", struct.pack(">HB", 50, 0))
    tx(b"u", "é✓ ok\n".encode("utf-32-be")); until(lambda: open(f).read(), 5)
    check("typing by key and by character", open(f).read() == "Hesk1é✓ ok\n", repr(open(f).read()))
    v0, b0, l0, t0 = got.get(b"V", 0), st["vbytes"], st["lbytes"], time.time()
    c0 = sum(map(int, open(f"/proc/{p.pid}/stat").read().split()[13:15]))
    play = subprocess.Popen(["ffmpeg", "-v", "error", "-re", "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=60", "-t", "8", "-pix_fmt", "bgra", "-f", "xv" if False else "null", "-"]) if False else subprocess.Popen(["sh", "-c", "command -v ffplay >/dev/null && timeout 8 ffplay -v error -fs -f lavfi testsrc2=size=1280x720:rate=60"], env=env)
    play.wait(); dt = time.time() - t0; c = sum(map(int, open(f"/proc/{p.pid}/stat").read().split()[13:15])) - c0
    print(f"     full-screen motion: {(got.get(b'V',0)-v0)/dt:.0f} fps, {(st['vbytes']-b0)*8/dt/1e6:.1f} Mbit/s, {c/dt:.0f}% of one core")
p.stdin.close(); check("stops when the viewer goes", p.wait(5) == 0)
sys.exit(not ok)
