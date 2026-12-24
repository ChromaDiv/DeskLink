#!/usr/bin/env python3
"""End-to-end check of the Wayland main screen: python3 test-wayland.py [out.png]
Run it on a test machine as the logged-in user: it opens a window there, types and clicks in it.
Without a GNOME session it starts one with a pretend monitor."""
import json, os, re, struct, subprocess, sys, threading, time, zlib
here = os.path.dirname(os.path.realpath(__file__)); LOG = "/tmp/desklink-events"
APP = '''
import gi, sys, os
gi.require_version("Gtk", "4.0"); from gi.repository import Gtk, Gdk, GLib
log = open("/tmp/desklink-events", "w", buffering=1)
def on(app):
    w = Gtk.ApplicationWindow(application=app); w.fullscreen(); a = Gtk.DrawingArea(); a.set_focusable(True); w.set_child(a)
    def draw(_, c, W, H):
        c.set_source_rgb(1, 0, 0); c.paint(); c.set_source_rgb(0, 0, 1); c.rectangle(0, 0, W / 2, H); c.fill()
        c.set_source_rgb(1, 1, 1); c.set_font_size(40); c.move_to(60, 100); c.show_text("DeskLink on Wayland")
    a.set_draw_func(draw)
    g = Gtk.GestureClick(button=0); g.connect("pressed", lambda g, n, x, y: print("click", g.get_current_button(), round(x), round(y), file=log)); a.add_controller(g)
    k = Gtk.EventControllerKey(); k.connect("key-pressed", lambda k, v, c, s: print("key", Gdk.keyval_name(v), file=log)); w.add_controller(k)
    s = Gtk.EventControllerScroll.new(Gtk.EventControllerScrollFlags.VERTICAL); s.connect("scroll", lambda s, x, y: print("scroll", y, file=log)); a.add_controller(s)
    clip = a.get_clipboard()
    def got(c, r):
        try: print("clip", c.read_text_finish(r), file=log)
        except GLib.GError: pass
    def changed(c):
        if not c.is_local(): c.read_text_async(None, got)
    clip.connect("changed", changed)
    def cmd():
        if os.path.exists("/tmp/desklink-copy"): clip.set(open("/tmp/desklink-copy").read()); os.remove("/tmp/desklink-copy")
        return True
    GLib.timeout_add(100, cmd); w.present(); a.grab_focus(); print("size", w.get_width(), file=log)
app = Gtk.Application(application_id="com.mymaclab.desklinktest"); app.connect("activate", on); app.run()
'''
run = f"/run/user/{os.getuid()}"
env = dict(os.environ, XDG_RUNTIME_DIR=run, DBUS_SESSION_BUS_ADDRESS=f"unix:path={run}/bus")
started = []
import atexit; atexit.register(lambda: [q.terminate() for q in reversed(started)])
if subprocess.run(["pgrep", "-xu", str(os.getuid()), "gnome-shell"], capture_output=True).returncode:
    subprocess.run(["systemctl", "--user", "start", "pipewire", "wireplumber"], env=env)
    # As a service, like a real login: started by hand, GNOME 46 waits for its own Xwayland forever.
    subprocess.run(["systemd-run", "--user", "--unit=desklink-test-gnome", "--collect", "-E", "XDG_SESSION_TYPE=wayland", "-E", "XDG_CURRENT_DESKTOP=GNOME",
                    "gnome-shell", "--wayland", "--headless", "--virtual-monitor", "1920x1080", "--virtual-monitor", "1280x720"], env=env, check=True)
    time.sleep(8)
ok = True
def check(name, c, extra=""):
    global ok; ok &= bool(c); print("PASS" if c else "FAIL", name, extra, flush=True)
info = json.loads(subprocess.run([here + "/desklink", "info"], capture_output=True, text=True).stdout)
main = [s for s in info["sessions"] if s["display"] == "wayland"]; check("listed as the main screen", main, main)
open(LOG, "w").close()
wd = next((f for f in os.listdir(run) if re.fullmatch(r"wayland-\d+", f)), "wayland-0")
app = subprocess.Popen(["python3", "-c", APP], env=dict(env, WAYLAND_DISPLAY=wd, GDK_BACKEND="wayland", GSK_RENDERER="cairo", GDK_DEBUG="no-portals"), stdout=subprocess.DEVNULL, stderr=open("/tmp/desklink-app.log", "w")); started.append(app)
for _ in range(60):
    if "size" in open(LOG).read(): break
    time.sleep(.5)
time.sleep(1)
p = subprocess.Popen([here + "/desklink", "attach", "wayland"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
lock = threading.Lock(); st = dict(size=(0, 0), canvas=b"", exact=set(), clip=None, cursor=0, hello=None, v=0)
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
            n, t = struct.unpack(">Ic", need(5)); b = need(n)
            if t == b"S": st["canvas"] = bytearray(4 * struct.unpack(">HH", b)[0] * struct.unpack(">HH", b)[1]); st["exact"] = set(); st["size"] = struct.unpack(">HH", b)
            elif t == b"H": st["hello"] = json.loads(b)
            elif t == b"V":
                st["v"] += 1
                for i in range(struct.unpack(">H", b[4:6])[0]):
                    x, y, w, h = struct.unpack(">4H", b[8 + i * 8:16 + i * 8])
                    for q in range(x // 64, (x + w + 63) // 64): st["exact"].discard((q, y // 64))
                tx(b"a", b[:4])
            elif t == b"L":
                seq, x, y, w, h = struct.unpack(">I4H", b[:12]); raw = zlib.decompress(b[12:]); W = st["size"][0]
                for r in range(h): o = ((y + r) * W + x) * 4; st["canvas"][o:o + w * 4] = raw[r * w * 4:(r + 1) * w * 4]
                for q in range(x // 64, (x + w + 63) // 64): st["exact"].add((q, y // 64))
                tx(b"a", b[:4])
            elif t == b"T": st["clip"] = b
            elif t == b"C": st["cursor"] += 1
    except (EOFError, ValueError, OSError): pass
threading.Thread(target=rx, daemon=True).start()
def until(f, s=10):
    e = time.time() + s
    while time.time() < e:
        if f(): return True
        time.sleep(0.02)
    return False
def full(): W, H = st["size"]; return W and len(st["exact"]) == -(-W // 64) * -(-H // 64)
def log(): return open(LOG).read()
def px(x, y): o = (y * st["size"][0] + x) * 4; return tuple(st["canvas"][o:o + 3])
def png(path):
    W, H = st["size"]; subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "bgra", "-video_size", f"{W}x{H}", "-i", "-", path], input=bytes(st["canvas"]))
check("whole screen becomes exact", until(full, 15), st["size"]); print("     hello", str(st["hello"])[:300])
tx(b"m", struct.pack(">HH", 900, 500)); tx(b"b", bytes([1, 1])); tx(b"b", bytes([1, 0])); time.sleep(1.5)  # GNOME starts in its overview: this opens the window
tx(b"b", bytes([1, 1])); tx(b"b", bytes([1, 0])); time.sleep(1); until(full)
W, H = st["hello"]["monitors"][0][2:]
check("exact colours", px(W // 4, H // 2) == (255, 0, 0) and px(W * 3 // 4, H // 2) == (0, 0, 255), (px(W // 4, H // 2), px(W * 3 // 4, H // 2)))
if len(sys.argv) > 1: png(sys.argv[1])
for _ in range(3): # the overview's animation can swallow a click
    if until(lambda: "click 1 900 500" in log(), 1): break
    tx(b"b", bytes([1, 1])); tx(b"b", bytes([1, 0]))
check("click lands where it should", "click 1 900 500" in log(), log().strip()[-60:])
tx(b"m", struct.pack(">HH", 200, 300)); tx(b"b", bytes([3, 1])); tx(b"b", bytes([3, 0])); check("right click", until(lambda: "click 3 200 300" in log(), 3))
tx(b"w", struct.pack(">hh", 0, -2)); check("scroll down", until(lambda: re.search(r"scroll [12]", log()), 3))
for code in (43, 26, 39, 45): tx(b"k", struct.pack(">HB", code, 1)); tx(b"k", struct.pack(">HB", code, 0))
check("keys", until(lambda: re.findall(r"key (\w+)", log())[-4:] == ["h", "e", "s", "k"], 3), re.findall(r"key (\w+)", log()))
typed = len(re.findall(r"key (\w+)", log())); tx(b"u", "Ab1é✓".encode("utf-32-be")); time.sleep(1.5); keys = re.findall(r"key (\w+)", log())[typed:]
check("typing characters", [k for k in keys if not k.startswith(("Shift", "ISO"))][:3] == ["A", "b", "1"], keys)
print("     characters missing from the layout:", "typed" if "eacute" in keys else "not typed")
n = len(re.findall("key a\n", log())); tx(b"k", struct.pack(">HB", 38, 1)); time.sleep(1.2); tx(b"k", struct.pack(">HB", 38, 0)); time.sleep(.3)
n2 = len(re.findall("key a\n", log())); time.sleep(.5); check("a held key repeats, and stops", n2 - n > 5 and len(re.findall("key a\n", log())) == n2, n2 - n)
tx(b"t", "hello from the Mac سلام".encode()); check("clipboard to remote", until(lambda: "clip hello from the Mac سلام" in log(), 6))
open("/tmp/desklink-copy.t", "w").write("copied on Wayland ✓"); os.rename("/tmp/desklink-copy.t", "/tmp/desklink-copy")
check("clipboard from remote", until(lambda: st["clip"] == "copied on Wayland ✓".encode(), 6), st["clip"])
check("pointer shape", st["cursor"] > 0, st["cursor"])
mons = st["hello"]["monitors"]
if len(mons) > 1:
    one, both = tuple(mons[1][2:]), (max(m[0] + m[2] for m in mons), max(m[1] + m[3] for m in mons))
    check("all monitors together", st["size"] == both, st["size"])
    for v, want in ((1, one), (0, tuple(mons[0][2:]))):
        tx(b"o", struct.pack(">BI", 5, v)); check(f"monitor {v + 1} alone", until(lambda: st["size"] == want and full(), 12), st["size"])
    time.sleep(.5); tx(b"m", struct.pack(">HH", 700, 400)); tx(b"b", bytes([1, 1])); tx(b"b", bytes([1, 0])); check("click on it", until(lambda: "click 1 700 400" in log(), 3))
modes = [m for m in st["hello"]["modes"] if tuple(m) != st["size"]]
if modes:
    old = st["size"]; tx(b"r", struct.pack(">HH", *modes[0])); check(f"resolution {modes[0]}", until(lambda: st["size"] == tuple(modes[0]) and full(), 12), st["size"])
    tx(b"r", struct.pack(">HH", *old)); check("and back", until(lambda: st["size"] == old and full(), 12), st["size"])
def scale(to): # like Settings > Displays
    import gi; from gi.repository import Gio, GLib
    os.environ.update(env); D = "org.gnome.Mutter.DisplayConfig"; bus = Gio.bus_get_sync(Gio.BusType.SESSION)
    do = lambda m, a=None: bus.call_sync(D, "/org/gnome/Mutter/DisplayConfig", D, m, a, None, 0, 5000, None).unpack()
    serial, ms, ls, _ = do("GetCurrentState"); mode = {m[0][0]: next(x[0] for x in m[1] if x[6].get("is-current")) for m in ms}
    do("ApplyMonitorsConfig", GLib.Variant("(uua(iiduba(ssa{sv}))a{sv})", (serial, 1, [(0, 0, to, 0, True, [(ls[0][5][0][0], mode[ls[0][5][0][0]], {})])], {})))
try:
    if modes and [1920, 1080] in modes: tx(b"r", struct.pack(">HH", 1920, 1080)); until(lambda: st["size"] == (1920, 1080), 8); time.sleep(1)
    size = st["size"]; scale(2.0); time.sleep(3); until(full); tx(b"m", struct.pack(">HH", 900, 500)); tx(b"b", bytes([1, 1])); tx(b"b", bytes([1, 0]))
    check("200 % scaling: full sharpness, clicks still land", st["size"] == size and until(lambda: "click 1 450 250" in log(), 3), (st["size"], log().strip()[-40:]))
    if modes and [1920, 1080] in modes: tx(b"r", struct.pack(">HH", *old)); time.sleep(2)
except Exception as e: check("200 % scaling", False, e)
p.stdin.close()
try: check("stops when the viewer goes", p.wait(5) == 0)
except subprocess.TimeoutExpired: check("stops when the viewer goes", False); p.kill()
sys.exit(not ok)
