#!/usr/bin/env python3
"""End-to-end check of a Windows PC, run on the Mac: python3 test-windows.py [out.png] -- ssh arguments host
Only for a test machine: it opens a window on its screen, types, clicks and changes the resolution. Set DeskLink up there first."""
import atexit, base64, json, os, re, struct, subprocess, sys, threading, time, zlib
cut = sys.argv.index("--"); SSH = ["ssh", *sys.argv[cut + 1:]]; out = sys.argv[1] if cut > 1 else None
APP = r'''
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @"
using System; using System.Drawing; using System.IO; using System.Windows.Forms; using System.Runtime.InteropServices;
public class T : Form {
  [DllImport("user32")] public static extern bool SetProcessDpiAwarenessContext(IntPtr c);
  [DllImport("user32")] static extern bool OpenClipboard(IntPtr w); [DllImport("user32")] static extern bool EmptyClipboard(); [DllImport("user32")] static extern bool CloseClipboard();
  [DllImport("user32")] static extern IntPtr SetClipboardData(uint f, IntPtr h); [DllImport("user32", CharSet = CharSet.Unicode)] static extern uint RegisterClipboardFormatW(string s);
  void Secret() { OpenClipboard(Handle); EmptyClipboard(); SetClipboardData(13, Marshal.StringToHGlobalUni("secret")); SetClipboardData(RegisterClipboardFormatW("ExcludeClipboardContentFromMonitorProcessing"), Marshal.StringToHGlobalUni("1")); CloseClipboard(); }
  public static string Log = @"C:\ProgramData\desklink-test.log"; int step;
  static void W(string s) { for (int i = 0; i < 20; i++) try { File.AppendAllText(Log, s + "\n"); return; } catch (IOException) { System.Threading.Thread.Sleep(5); } }
  public T() { FormBorderStyle = FormBorderStyle.None; WindowState = FormWindowState.Maximized; TopMost = true; KeyPreview = true; DoubleBuffered = true; Text = "DeskLink test";
    Timer t = new Timer(); t.Interval = 100; t.Tick += delegate {
      if (File.Exists(Log + ".cmd")) { string c; try { c = File.ReadAllText(Log + ".cmd"); File.Delete(Log + ".cmd"); } catch (IOException) { return; }
        if (c.StartsWith("copy ")) Clipboard.SetText(c.Substring(5)); if (c == "secret") Secret();  if (c == "clip") W("clip " + Clipboard.GetText()); if (c == "picture") { Bitmap b = new Bitmap(33, 7); b.SetPixel(3, 2, Color.Lime); Clipboard.SetImage(b); }
        if (c == "haspicture") W("picture " + (Clipboard.ContainsImage() ? Clipboard.GetImage().Width : 0)); if (c == "beep") new System.Media.SoundPlayer(@"C:\Windows\Media\Alarm01.wav").Play(); if (c == "move") { step = 1; ((Timer)t).Interval = 15; } if (c == "still") step = 0; if (c == "quit") Close(); if (c == "front") { Activate(); W("front"); } }
      if (step > 0) { step++; Invalidate(); } }; t.Start(); Shown += delegate { Activate(); W("size " + ClientSize.Width + " " + ClientSize.Height); }; }
  protected override void OnPaint(PaintEventArgs e) { Graphics g = e.Graphics; int w = ClientSize.Width, h = ClientSize.Height;
    if (step > 0) { using (var b = new System.Drawing.Drawing2D.LinearGradientBrush(new Rectangle(-step * 7 % 400 - 400, 0, 400, 400), Color.Navy, Color.Orange, 30f)) g.FillRectangle(b, 0, 0, w, h);
      using (Font f = new Font("Segoe UI", 14)) for (int y = -(step * 9 % 60); y < h; y += 60) g.DrawString("The quick brown fox jumps over the lazy dog, again and again. 0123456789 The quick brown fox jumps", f, Brushes.White, 40, y); W("paint"); return; }
    g.Clear(Color.Red); g.FillRectangle(Brushes.Blue, 0, 0, w / 2, h); g.DrawString("DeskLink on Windows", new Font("Segoe UI", 30), Brushes.White, 60, 60); }
  protected override void OnMouseDown(MouseEventArgs e) { W("click " + e.Button + " " + e.X + " " + e.Y); }
  protected override void OnMouseWheel(MouseEventArgs e) { W("wheel " + e.Delta); }
  protected override void OnKeyDown(KeyEventArgs e) { W("down " + e.KeyCode); }
  protected override void OnKeyUp(KeyEventArgs e) { W("up " + e.KeyCode); }
  protected override void OnKeyPress(KeyPressEventArgs e) { W("char " + ((int)e.KeyChar)); }
}
"@
[T]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null
[Windows.Forms.Application]::Run((New-Object T))
'''
START = r'''
$ProgressPreference='SilentlyContinue'; Get-CimInstance Win32_Process -Filter "Name='powershell.exe' and CommandLine like '%desklink-test.ps1%'" | % { Stop-Process -Force $_.ProcessId }
$l='C:\ProgramData\desklink-test.log'; Remove-Item $l,"$l.cmd" -EA 0; New-Item $l | Out-Null; icacls $l /grant '*S-1-5-32-545:F' | Out-Null
$u=(Get-CimInstance Win32_ComputerSystem).UserName
$a=New-ScheduledTaskAction -Execute powershell.exe -Argument '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File C:\ProgramData\desklink-test.ps1'
Register-ScheduledTask desklink-test -Action $a -Principal (New-ScheduledTaskPrincipal -UserId $u -LogonType Interactive -RunLevel Highest) -Force | Out-Null
Start-ScheduledTask desklink-test
'''
def ps(script, input=""):
    r = subprocess.run([*SSH, "powershell -NoProfile -EncodedCommand " + base64.b64encode(("$ProgressPreference='SilentlyContinue';" + script).encode("utf-16-le")).decode()], input=input, capture_output=True, text=True)
    return r.stdout
class Log: # one connection that keeps reading the window's log
    def __init__(s):
        s.t = ""; s.p = subprocess.Popen([*SSH, "powershell -NoProfile -Command \"[Console]::OutputEncoding=[Text.Encoding]::UTF8; Get-Content -Encoding UTF8 -Wait C:\\ProgramData\\desklink-test.log\""], stdout=subprocess.PIPE, text=True)
        threading.Thread(target=s.run, daemon=True).start()
    def run(s):
        for l in s.p.stdout: s.t += l
class Do: # and one that passes on commands
    def __init__(s): s.p = subprocess.Popen([*SSH, "powershell -NoProfile -Command \"Add-Type -Namespace N -Name K -MemberDefinition '[DllImport(\"\"\"kernel32\"\"\")] public static extern IntPtr GetStdHandle(int n);'; $in=New-Object IO.StreamReader (New-Object IO.FileStream ([N.K]::GetStdHandle(-10)),'Read',$false,1); while ($null -ne ($x=$in.ReadLine())) { [IO.File]::WriteAllText('C:\\ProgramData\\desklink-test.log.tmp',$x); Move-Item -Force C:\\ProgramData\\desklink-test.log.tmp C:\\ProgramData\\desklink-test.log.cmd }\""], stdin=subprocess.PIPE, text=True)
    def __call__(s, c): s.p.stdin.write(c + "\n"); s.p.stdin.flush()
ok = True
def check(name, c, extra=""):
    global ok; ok &= bool(c); print("PASS" if c else "FAIL", name, extra, flush=True)
def until(f, s=8):
    e = time.time() + s
    while time.time() < e:
        if f(): return True
        time.sleep(0.02)
    return False

ps("[IO.File]::WriteAllText('C:\\ProgramData\\desklink-test.ps1', [Console]::In.ReadToEnd())", APP)
ps(START); log = Log(); do = Do(); atexit.register(lambda: (log.p.kill(), do.p.kill())); check("test window opens", until(lambda: "size" in log.t, 30), log.t.strip())

t0 = time.time(); p = subprocess.Popen([*SSH, r"cmd /c %ProgramData%\DeskLink\desklink.exe attach screen"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
lock = threading.Lock(); st = dict(size=(0, 0), canvas=b"", exact=set(), clip=None, pic=None, cursor=0, hello=None, v=0, vb=0, l=0, snd=0, loud=0, err=None, pong=0, h264=b"", first=0)
def tx(t, b=b""):
    with lock: p.stdin.write(struct.pack(">I", len(b)) + t + b)
def need(n):
    b = bytearray()
    while len(b) < n:
        c = p.stdout.read(n - len(b))
        if not c: raise EOFError
        b += c
    return bytes(b)
def rx():
    try:
        while True:
            n, t = struct.unpack(">Ic", need(5)); b = need(n)
            if t == b"S": W, H = struct.unpack(">HH", b); st["canvas"] = bytearray(4 * W * H); st["exact"] = set(); st["size"] = (W, H); st["h264"] = b""; st["first"] = st["first"] or time.time()
            elif t == b"H": st["hello"] = json.loads(b)
            elif t == b"V":
                tx(b"a", b[:4]); st["v"] += 1; k = struct.unpack(">H", b[4:6])[0]; st["vb"] += n
                if len(st["h264"]) < 30 << 20: st["h264"] += b[8 + k * 8:]
                for i in range(k):
                    x, y, w, h = struct.unpack(">4H", b[8 + i * 8:16 + i * 8])
                    for q in range(x // 64, (x + w + 63) // 64): st["exact"].discard((q, y // 64))
            elif t == b"L":
                tx(b"a", b[:4]); st["l"] += 1; seq, x, y, w, h = struct.unpack(">I4H", b[:12]); raw = zlib.decompress(b[12:]); W = st["size"][0]
                for r in range(h): o = ((y + r) * W + x) * 4; st["canvas"][o:o + w * 4] = raw[r * w * 4:(r + 1) * w * 4]
                for q in range(x // 64, (x + w + 63) // 64): st["exact"].add((q, y // 64))
            elif t == b"T": st["clip"] = b.decode()
            elif t == b"I": st["pic"] = b
            elif t == b"C": st["cursor"] += 1
            elif t == b"P": st["snd"] += 1; st["loud"] = max(st["loud"], max(abs(v[0]) for v in struct.iter_unpack("<h", b)))
            elif t == b"Q": st["pong"] = time.time() - struct.unpack(">d", b)[0]
            elif t == b"E": st["err"] = b.decode()
    except (EOFError, ValueError, OSError): pass
threading.Thread(target=rx, daemon=True).start()
def full(): W, H = st["size"]; return W and len(st["exact"]) == -(-W // 64) * -(-H // 64)
def px(x, y): o = (y * st["size"][0] + x) * 4; return tuple(st["canvas"][o:o + 3])
def click(b, x, y): tx(b"m", struct.pack(">HH", x, y)); tx(b"b", bytes([b, 1])); tx(b"b", bytes([b, 0]))
def key(c, on=None):
    for v in ([1, 0] if on is None else [on]): tx(b"k", struct.pack(">HB", c + 8, v))
check("whole screen becomes exact", until(full, 20), f"{st['size']}, first picture after {st['first'] - t0:.1f} s, video {st['v']}, tiles {st['l']} {st['err'] or ''}")
print("     hello", str(st["hello"])[:330]); W, H = st["size"]; do("front"); time.sleep(.6); until(full)
check("exact colours", px(W // 4, H // 2) == (255, 0, 0) and px(W * 3 // 4, H // 2) == (0, 0, 255), (px(W // 4, H // 2), px(W * 3 // 4, H // 2)))
if out: subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "bgra", "-video_size", f"{W}x{H}", "-i", "-", out], input=bytes(st["canvas"]))
tx(b"q", struct.pack(">d", time.time())); check("answers", until(lambda: st["pong"], 3), f"{st['pong'] * 1000:.1f} ms")
for x, y in ((700, 401), (1, 2), (W - 2, H - 3)): click(1, x, y); check(f"click at {x},{y}", until(lambda: f"click Left {x} {y}\n" in log.t, 4), re.findall("click.*", log.t)[-1:])
click(3, 300, 300); check("right click", until(lambda: "click Right 300 300" in log.t, 3)); click(2, 310, 300); check("middle click", until(lambda: "click Middle 310" in log.t, 3)); click(8, 320, 300); check("back button", until(lambda: "click XButton1" in log.t, 3))
tx(b"w", struct.pack(">hh", 0, -2)); check("wheel", until(lambda: "wheel -240" in log.t, 3))
def since(f):
    n = len(log.t); f(); time.sleep(1.2); return log.t[n:]
r = since(lambda: [key(42, 1), key(35), key(42, 0), key(18), key(31), key(37)]); check("keys", "".join(chr(int(c)) for c in re.findall(r"char (\d+)", r)) == "Hesk", r.split("\n")[:3])
r = since(lambda: [key(103), key(111), key(97, 1), key(97, 0), key(59)]); check("arrows, Delete, right Ctrl, F1", all("down " + k in r for k in ("Up", "Delete", "ControlKey", "F1")), re.findall("down (.*)", r))
r = since(lambda: tx(b"u", "Zé✓😀\n".encode("utf-32-be"))); check("any character", "".join(chr(int(c)) for c in re.findall(r"char (\d+)", r)).encode("utf-16-le", "surrogatepass") == "Zé✓😀\r".encode("utf-16-le"), re.findall(r"char (\d+)", r))
r = since(lambda: [key(30, 1), time.sleep(1), key(30, 0)]); n = r.count("char 97"); check("a held key repeats, and stops", 8 < n < 30 and since(lambda: None).count("char 97") == 0, n)
tx(b"t", "from the Mac\nسلام".encode()); time.sleep(.6); do("clip"); check("text to Windows", until(lambda: "clip from the Mac" in log.t and "سلام" in log.t, 5)); check("and not bounced back", st["clip"] is None, st["clip"])
do("copy copied on Windows ✓"); check("text from Windows", until(lambda: st["clip"] == "copied on Windows ✓", 5), st["clip"])
do("secret"); time.sleep(1); check("a password manager's copy stays there", st["clip"] == "copied on Windows ✓", st["clip"])
do("picture"); check("picture from Windows", until(lambda: st["pic"] and st["pic"][:4] == b"\x89PNG", 5), st["pic"] and struct.unpack(">II", st["pic"][16:24]))
if st["pic"]: do("copy x"); time.sleep(.6); tx(b"i", st["pic"]); time.sleep(1); do("haspicture"); check("picture to Windows", until(lambda: "picture 33" in log.t, 5), re.findall("picture.*", log.t))
do("beep"); check("sound", until(lambda: st["loud"] > 500, 6), f"{st['snd']} packets, loudest {st['loud']}")
check("pointer shape", st["cursor"] > 0, st["cursor"])
def motion(name):
    do("move"); time.sleep(1.5); a, b, c, d = st["v"], st["vb"], log.t.count("paint"), time.time(); time.sleep(4); e = time.time() - d
    print(f"     {name}, full-screen motion: {(st['v'] - a) / e:.0f} fps, {(st['vb'] - b) * 8 / e / 1e6:.1f} Mbit/s; the window painted {(log.t.count('paint') - c) / e:.0f} times a second")
    do("still"); time.sleep(.5); check("exact again after motion", until(full, 10))
motion(st["size"])
open(os.environ["KEEP"], "wb").write(st["h264"]) if os.environ.get("KEEP") else None
old = st["size"]; modes = [m for m in st["hello"]["modes"] if tuple(m) != old and m[0] <= 1920 and m[0] >= 1024]
if modes:
    m = modes[0]; tx(b"r", struct.pack(">HH", *m)); check(f"resolution {m}", until(lambda: st["size"] == tuple(m) and full(), 15), st["size"])
    time.sleep(1); click(1, 500, 300); check("click there", until(lambda: "click Left 500 300" in log.t, 4))
    motion(st["size"]); tx(b"r", struct.pack(">HH", *old)); check("and back", until(lambda: st["size"] == old and full(), 15), st["size"])
do("quit"); p.stdin.close()
try: check("stops when the viewer goes", p.wait(6) is not None and until(lambda: "0" in ps("@(Get-Process desklink -EA 0).Count"), 8), p.returncode)
except subprocess.TimeoutExpired: check("stops when the viewer goes", False); p.kill()
do.p.stdin.close(); log.p.kill(); ps(START.split("; ")[1].split("\n")[0] + "; Unregister-ScheduledTask desklink-test -Confirm:$false; Remove-Item C:\\ProgramData\\desklink-test.*")
sys.exit(not ok)
