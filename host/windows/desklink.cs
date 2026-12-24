// DeskLink for Windows: shows this PC's screen over SSH. Speaks the protocol described in ../desklink-stream.c.
// Two messages are its own: P, sound as 16-bit 48 kHz stereo samples; E, the reason it gave up.
// Compiled on the PC by the C# 5 compiler that is part of Windows (see install.ps1); needs nothing else.
//
//   desklink info                JSON about this PC
//   desklink ls HEX              JSON: what is in a folder (its path as UTF-8, in hex, so no shell touches it)
//   desklink downloads           the Downloads folder
//   desklink attach              stream the screen over stdin/stdout
//   desklink selftest
//
// An SSH login lives in a session of its own that has no screen. So `attach` runs the scheduled task "DeskLink",
// which only administrators may do; as the system it starts `stream` on the screen's session (that is what lets
// it show the sign-in screen and administrator prompts), and the two talk over a pipe only they can open.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.IO.Compression;
using System.IO.Pipes;
using System.Linq;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Win32;

static unsafe class Program {
    const int VERSION = 2;

    [MTAThread] static int Main(string[] a) {
        string c = a.Length > 0 ? a[0] : "";
        try {
            if (c == "info") { Info(); return 0; }
            if (c == "ls" && a.Length == 2) { List(a[1]); return 0; }
            if (c == "downloads") { Print(Slash(Path.Combine(Home, "Downloads"))); return 0; }
            if (c == "attach") return Attach();
            if (c == "broker" && a.Length == 2) { Broker(a[1]); return 0; }
            if (c == "stream" && a.Length == 2) { new Streamer(a[1]).Run(); return 0; }
            if (c == "clip" && a.Length == 2) { Clip.Main(a[1]); return 0; }
            if (c == "selftest") { SelfTest(); Print("self-test passed"); return 0; }
        } catch (Exception e) { Complain(e.Message); return 1; }
        Complain("the Mac app runs this over SSH");
        return 2;
    }

    static void Print(string s) { byte[] b = Encoding.UTF8.GetBytes(s + "\n"); using (Stream o = Console.OpenStandardOutput()) o.Write(b, 0, b.Length); }
    static void Complain(string s) { byte[] b = Encoding.UTF8.GetBytes("desklink: " + s + "\n"); using (Stream o = Console.OpenStandardError()) o.Write(b, 0, b.Length); }
    static string Home { get { return Environment.GetFolderPath(Environment.SpecialFolder.UserProfile); } }
    static string Slash(string p) { return "/" + p.Replace('\\', '/').TrimEnd('/'); } // C:\Users → /C:/Users, as SFTP has it
    static string Q(string s) {
        StringBuilder b = new StringBuilder("\"");
        foreach (char c in s ?? "") { if (c == '"' || c == '\\') b.Append('\\').Append(c); else if (c < ' ') b.AppendFormat("\\u{0:x4}", (int)c); else b.Append(c); }
        return b.Append('"').ToString();
    }

    static void Info() {
        string os = "Windows", mac = "";
        using (RegistryKey k = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64).OpenSubKey(@"SOFTWARE\Microsoft\Windows NT\CurrentVersion")) {
            os = Convert.ToString(k.GetValue("ProductName"));
            if (int.Parse(Convert.ToString(k.GetValue("CurrentBuild"))) >= 22000) os = os.Replace("Windows 10", "Windows 11"); // Windows 11 still says 10 there
            os += " " + k.GetValue("DisplayVersion");
        }
        foreach (NetworkInterface n in NetworkInterface.GetAllNetworkInterfaces()) {
            byte[] m = n.GetPhysicalAddress().GetAddressBytes();
            if (n.OperationalStatus == OperationalStatus.Up && m.Length == 6 && n.GetIPProperties().GatewayAddresses.Count > 0) { mac = BitConverter.ToString(m).Replace('-', ':').ToLowerInvariant(); break; }
        }
        IntPtr p; int len; string user = "";
        if (Native.WTSQuerySessionInformationW(IntPtr.Zero, Native.WTSGetActiveConsoleSessionId(), 5, out p, out len)) { user = Marshal.PtrToStringUni(p); Native.WTSFreeMemory(p); }
        Print("{\"version\":" + VERSION + ",\"host\":" + Q(Environment.MachineName) + ",\"os\":" + Q(os.Trim()) + ",\"mac\":" + Q(mac)
            + ",\"desktops\":[],\"wayland\":false,\"sessions\":[{\"display\":\"screen\",\"kind\":\"physical\",\"name\":\"Main screen\",\"started\":0,\"width\":0,\"height\":0,\"note\":"
            + Q(user == "" ? "At the sign-in screen" : user + " is signed in") + "}]}");
    }

    static string FromHex(string h) { byte[] b = new byte[h.Length / 2]; for (int i = 0; i < b.Length; i++) b[i] = Convert.ToByte(h.Substring(i * 2, 2), 16); return Encoding.UTF8.GetString(b); }

    static void List(string hex) {
        string p = FromHex(hex); List<string> o = new List<string>();
        if (p == "~") p = Slash(Home);
        if (p.Trim('/') == "") {
            foreach (DriveInfo d in DriveInfo.GetDrives()) if (d.IsReady) o.Add("{\"name\":" + Q(d.Name.TrimEnd('\\')) + ",\"dir\":true,\"size\":0}");
            p = "/";
        } else {
            string dir = p.TrimStart('/').Replace('/', '\\') + "\\";
            IEnumerable<FileSystemInfo> all = new DirectoryInfo(dir).EnumerateFileSystemInfos();
            foreach (FileSystemInfo e in all.OrderBy(x => x is DirectoryInfo ? 0 : 1).ThenBy(x => x.Name, StringComparer.CurrentCultureIgnoreCase)) {
                if ((e.Attributes & (FileAttributes.Hidden | FileAttributes.System)) != 0) continue;
                FileInfo f = e as FileInfo;
                o.Add("{\"name\":" + Q(e.Name) + ",\"dir\":" + (f == null ? "true" : "false") + ",\"size\":" + (f == null ? 0 : f.Length) + "}");
            }
        }
        Print("{\"path\":" + Q(p) + ",\"entries\":[" + string.Join(",", o) + "]}");
    }

    // ---- from the SSH login to the screen

    static int Attach() {
        if (!new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator))
            throw new Exception("Sign in as an administrator of this PC to see its screen.");
        string name = Guid.NewGuid().ToString("N");
        PipeSecurity sec = new PipeSecurity();
        foreach (WellKnownSidType w in new[] { WellKnownSidType.LocalSystemSid, WellKnownSidType.BuiltinAdministratorsSid })
            sec.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(w, null), PipeAccessRights.FullControl, AccessControlType.Allow));
        using (NamedPipeServerStream pipe = new NamedPipeServerStream("desklink-" + name, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous, 1 << 20, 1 << 16, sec)) {
            dynamic s = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service"));
            s.Connect();
            s.GetFolder("\\").GetTask("DeskLink").Run(name);
            IAsyncResult r = pipe.BeginWaitForConnection(null, null);
            if (!r.AsyncWaitHandle.WaitOne(15000)) throw new Exception("The screen's side of DeskLink didn't start.");
            pipe.EndWaitForConnection(r);
            // Not Console.OpenStandardInput: before reading it waits for a signal that OpenSSH's pipe doesn't always give.
            Stream i = new FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle(Native.GetStdHandle(-10), false), FileAccess.Read, 1), o = Console.OpenStandardOutput();
            Thread t = new Thread(() => { Copy(i, pipe); Environment.Exit(0); }); // the viewer left: the pipe closes with us
            t.IsBackground = true; t.Start();
            Copy(pipe, o);
        }
        return 255; // the screen's side ended (someone signed out, or the display driver failed): the app connects again
    }
    static void Copy(Stream a, Stream b) {
        byte[] buf = new byte[1 << 17]; int n;
        try { while ((n = a.Read(buf, 0, buf.Length)) > 0) { b.Write(buf, 0, n); b.Flush(); } } catch (IOException) { } catch (ObjectDisposedException) { }
    }

    static void Broker(string name) {
        if (name.Length != 32 || !name.All(Uri.IsHexDigit)) throw new Exception("bad name");
        uint id = Native.WTSGetActiveConsoleSessionId(); IntPtr t, d;
        Native.Check(Native.OpenProcessToken(Native.GetCurrentProcess(), 0xF01FF, out t));
        Native.Check(Native.DuplicateTokenEx(t, 0x2000000, IntPtr.Zero, 2, 1, out d));
        Native.Check(Native.SetTokenInformation(d, 12, ref id, 4));
        OnScreen(d, "stream " + name);
    }
    public static void OnScreen(IntPtr token, string args) {
        Native.STARTUPINFO si = new Native.STARTUPINFO(); si.cb = Marshal.SizeOf(si); si.desktop = "winsta0\\default";
        Native.PROCESS_INFORMATION pi;
        string exe = Process.GetCurrentProcess().MainModule.FileName;
        Native.Check(Native.CreateProcessAsUserW(token, exe, new StringBuilder("\"" + exe + "\" " + args), IntPtr.Zero, IntPtr.Zero, false, 0x08000000, IntPtr.Zero, null, ref si, out pi));
        Native.CloseHandle(pi.process); Native.CloseHandle(pi.thread);
    }

    static void Assert(bool b, string what) { if (!b) throw new Exception("self-test: " + what); }
    static void SelfTest() {
        byte[] b = new byte[4]; Wire.P32(b, 0, 0x80a1b2c3); Assert(Wire.G32(b, 0) == 0x80a1b2c3, "bytes");
        Assert(FromHex("2f433a2fc3a9") == "/C:/é" && Slash("C:\\Users\\") == "/C:/Users" && Q("a\"\\\n") == "\"a\\\"\\\\\\u000a\"", "paths");
        Flow f = new Flow(); uint s = f.Send(300000); double r; Assert(!f.Open(out r), "window full"); f.Ack(s); Assert(f.Open(out r), "window open");
        Assert(Keys.Scan(30) == 0x1E && Keys.Scan(103) == 0xE048 && Keys.Scan(125) == 0xE05B && Keys.Scan(500) == 0, "keys");
        // zlib's own check value for this input
        Assert(BitConverter.ToString(Wire.Zlib(Encoding.ASCII.GetBytes("Wikipedia"), 9)).EndsWith("11-E6-03-98"), "zlib");
        // video: a grey picture in, a key frame with parameter sets out
        using (Encoder e = Encoder.TryOpen(640, 360)) {
            if (e == null) { Console.WriteLine("no H.264 encoder in this edition of Windows: everything goes as exact pixels"); return; }
            IntPtr nv = Marshal.AllocHGlobal(640 * 540); for (int i = 0; i < 640 * 540; i++) ((byte*)nv)[i] = 128;
            byte[] o = e.Encode(nv, true, 26);
            Assert(o != null && o.Length > 20 && o[0] == 0 && o[1] == 0, "H.264"); Assert(Encoder.IsKey(o), "key frame");
            o = e.Encode(nv, false, 26); Assert(o != null && !Encoder.IsKey(o), "second frame");
        }
    }
}

static class Wire {
    public static void P16(byte[] b, int i, int v) { b[i] = (byte)(v >> 8); b[i + 1] = (byte)v; }
    public static void P32(byte[] b, int i, uint v) { P16(b, i, (int)(v >> 16)); P16(b, i + 2, (int)(v & 0xffff)); }
    public static int G16(byte[] b, int i) { return b[i] << 8 | b[i + 1]; }
    public static uint G32(byte[] b, int i) { return (uint)G16(b, i) << 16 | (uint)G16(b, i + 2); }
    public static byte[] Zlib(byte[] raw, int n) { // .NET writes bare deflate; zlib adds a header and a checksum
        MemoryStream m = new MemoryStream(n / 4 + 64);
        m.WriteByte(0x78); m.WriteByte(0x01);
        using (DeflateStream d = new DeflateStream(m, CompressionLevel.Fastest, true)) d.Write(raw, 0, n);
        uint a = 1, c = 0; int i = 0;
        while (i < n) { int e = Math.Min(i + 5552, n); for (; i < e; i++) { a += raw[i]; c += a; } a %= 65521; c %= 65521; }
        byte[] t = new byte[4]; P32(t, 0, c << 16 | a); m.Write(t, 0, 4);
        return m.ToArray();
    }
}

// How much may be on its way: grows while the link keeps up, shrinks as soon as a queue builds. Same as the Linux side.
class Flow {
    struct Sent { public uint Seq, Bytes; public double At; }
    readonly Queue<Sent> sent = new Queue<Sent>();
    uint seq; double window = 256e3, inflight, minRtt = 9, minAt, cutAt;
    static readonly Stopwatch clock = Stopwatch.StartNew();
    public static double Now { get { return clock.Elapsed.TotalSeconds; } }

    public uint Send(int bytes) { lock (sent) { sent.Enqueue(new Sent { Seq = ++seq, Bytes = (uint)bytes, At = Now }); inflight += bytes; return seq; } }
    public void Ack(uint s) {
        lock (sent) {
            double t = Now;
            while (sent.Count > 0 && (int)(s - sent.Peek().Seq) >= 0) {
                Sent x = sent.Dequeue(); double rtt = t - x.At; bool limited = inflight > window * 0.5;
                inflight -= x.Bytes;
                if (rtt < minRtt || t - minAt > 30) { minRtt = rtt; minAt = t; }
                double queue = rtt - minRtt;
                if (queue > 0.1 && t - cutAt > Math.Max(rtt, 0.05)) { window *= 0.8; cutAt = t; } else if (queue < 0.05 && limited) window += x.Bytes;
                window = Math.Min(Math.Max(window, 64e3), 32e6);
            }
        }
    }
    public bool Open(out double rate) { lock (sent) { rate = window / Math.Max(minRtt, 0.02); return inflight < window && sent.Count < 4000; } }
}

// ---- COM without wrappers: call by position in the object's method table

static unsafe class Com {
    public static T Fn<T>(IntPtr o, int slot) where T : class { return (T)(object)Marshal.GetDelegateForFunctionPointer(((IntPtr**)o)[0][slot], typeof(T)); }
    public static void Free(ref IntPtr o) { if (o != IntPtr.Zero) { Marshal.Release(o); o = IntPtr.Zero; } }
    public static IntPtr Query(IntPtr o, string iid) { Guid g = new Guid(iid); IntPtr r; return Marshal.QueryInterface(o, ref g, out r) == 0 ? r : IntPtr.Zero; }
    public static void Ok(int hr, string what) { if (hr < 0) throw new Exception(what + " failed (0x" + hr.ToString("X8") + ")"); }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int F0(IntPtr o);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FU(IntPtr o, uint a);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FP(IntPtr o, IntPtr a);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FoP(IntPtr o, out IntPtr a);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FoU(IntPtr o, out uint a);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FUoP(IntPtr o, uint a, out IntPtr b);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FPoP(IntPtr o, IntPtr a, out IntPtr b);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FUP(IntPtr o, uint a, IntPtr b);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FUPU(IntPtr o, uint a, IntPtr b, uint c);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FGU(IntPtr o, ref Guid k, uint v);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FGL(IntPtr o, ref Guid k, ulong v);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FGG(IntPtr o, ref Guid k, ref Guid v);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FGP(IntPtr o, ref Guid k, void* v);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FGoP(IntPtr o, ref Guid k, out IntPtr v);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FL(IntPtr o, long v);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FLock(IntPtr o, out IntPtr p, IntPtr max, IntPtr cur);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FOut(IntPtr o, uint flags, uint n, void* buf, out uint status);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FRects(IntPtr o, uint size, void* buf, out uint need);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FAcquire(IntPtr o, uint ms, out Native.FRAME_INFO i, out IntPtr res);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FOutput(IntPtr o, out Native.OUTPUT_DESC d);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FTex(IntPtr o, uint* desc, IntPtr init, out IntPtr tex);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate void FCopy(IntPtr o, IntPtr dst, IntPtr src);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FMap(IntPtr o, IntPtr res, uint sub, uint type, uint flags, out Native.MAPPED m);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate void FUnmap(IntPtr o, IntPtr res, uint sub);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FEndpoint(IntPtr o, int flow, int role, out IntPtr dev);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FActivate(IntPtr o, ref Guid iid, int ctx, IntPtr par, out IntPtr r);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FAudioInit(IntPtr o, int mode, uint flags, long buffer, long period, byte* fmt, IntPtr session);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] public delegate int FAudioGet(IntPtr o, out IntPtr data, out uint frames, out uint flags, IntPtr a, IntPtr b);
}

// ---- H.264 by Media Foundation's software encoder, tuned to give every frame back at once
// shortcut: no graphics-card encoding; add the hardware transforms when a PC to test them on exists

unsafe class Encoder : IDisposable {
    IntPtr mft, api; readonly int w, h; uint outSize; long frame; int lastQp = -1;
    static readonly string FourCC = "-0000-0010-8000-00AA00389B71";

    public static Encoder TryOpen(int w, int h) {
        if (w > 4096 || h > 2304) return null; // more than it takes: such screens go as exact pixels
        Encoder e = new Encoder(w, h);
        try { e.Open(); return e; } catch (Exception x) { Log.Line("encoder: " + x.Message); e.Dispose(); return null; }
    }
    Encoder(int w, int h) { this.w = w; this.h = h; }

    static void Set(IntPtr t, string k, uint v) { Guid g = new Guid(k); Com.Fn<Com.FGU>(t, 21)(t, ref g, v); }
    static void Set(IntPtr t, string k, ulong v) { Guid g = new Guid(k); Com.Fn<Com.FGL>(t, 22)(t, ref g, v); }
    static void Set(IntPtr t, string k, Guid v) { Guid g = new Guid(k); Com.Fn<Com.FGG>(t, 24)(t, ref g, ref v); }
    int Option(string k, ushort vt, ulong v) { // a VARIANT
        ulong* x = stackalloc ulong[3]; x[0] = vt; x[1] = v; x[2] = 0; Guid g = new Guid(k);
        int r = Com.Fn<Com.FGP>(api, 9)(api, ref g, x);
        if (r < 0 && frame == 0) Log.Line("encoder option " + k.Substring(0, 8) + ": 0x" + r.ToString("X8"));
        return r;
    }
    IntPtr Type(string sub) {
        IntPtr t; Com.Ok(Native.MFCreateMediaType(out t), "MFCreateMediaType");
        Set(t, "48eba18e-f8c9-4687-bf11-0a74c9f96a8f", new Guid("73646976" + FourCC));
        Set(t, "f7e34c9a-42e8-4714-b74b-cb29d72c35e5", new Guid(sub + FourCC));
        Set(t, "1652c33d-d6b2-4012-b834-72030849a37d", (ulong)w << 32 | (uint)h); // size
        Set(t, "c459a2e8-3d2c-4e44-b132-fee5156c7bb0", 60ul << 32 | 1);           // rate
        Set(t, "e2724bb8-e676-4806-b4b2-a8d6efb44ccd", 2u);                       // progressive
        Set(t, "3e23d450-2c75-4d25-a00e-b91670d12327", 1u); Set(t, "dbfbe4d7-0740-4ee0-8192-850ab0e21935", 2u); // BT.709
        Set(t, "5fb0fce9-be5c-4935-a811-ec838f8eed93", 5u); Set(t, "c21b8ee5-b956-4071-8daf-325edf5cab11", 2u); // video range
        return t;
    }

    void Open() {
        Com.Ok(Native.MFStartup(0x20070, 1), "Media Foundation");
        Guid c = new Guid("6CA50344-051A-4DED-9779-A43305165E35"), i = new Guid("bf94c121-5b05-4e6f-8000-ba598961414d");
        Com.Ok(Native.CoCreateInstance(ref c, IntPtr.Zero, 1, ref i, out mft), "H.264 encoder");
        api = Com.Query(mft, "901db4c7-31ce-41a2-85dc-8fa0bf41b8da");
        if (api == IntPtr.Zero) throw new Exception("no ICodecAPI");
        Option("9c27891a-ed7a-40e1-88e8-b22727a024ee", 11, 0xffff);      // low latency
        Option("1c0608e9-370c-4710-8a58-cb6181c42423", 19, 3);           // by quality, not bit rate
        Option("8d390aac-dc5c-4200-b57f-814d04babab2", 19, 0);           // no B-frames
        Option("95f31b26-95a4-41aa-9303-246a7fc6eef1", 19, 0x7fffffff);  // key frames only when asked for
        Option("98332df8-03cd-476b-89fa-3f9e442dec9f", 19, 0);           // speed first
        Option("b0c8bf60-16f7-4951-a30b-1db1609293d6", 19, (ulong)Math.Min(Environment.ProcessorCount, 8));
        IntPtr o = Type("34363248"), n = Type("3231564E");
        Set(o, "20332624-fb0d-4d9e-bd0d-cbf6786c102e", 20000000u); Set(o, "ad76a80b-2d5c-4e0b-b375-64e520137036", 100u); // High profile
        int r = Com.Fn<Com.FUPU>(mft, 16)(mft, 0, o, 0);
        if (r >= 0) r = Com.Fn<Com.FUPU>(mft, 15)(mft, 0, n, 0);
        Com.Free(ref o); Com.Free(ref n); Com.Ok(r, "encoder format");
        uint* s = stackalloc uint[3]; Com.Ok(Com.Fn<Com.FUP>(mft, 7)(mft, 0, (IntPtr)s), "stream info");
        outSize = Math.Max(s[1], (uint)(w * h * 3 / 2));
        Com.Fn<Com.FUP>(mft, 23)(mft, 0x10000000, IntPtr.Zero); Com.Fn<Com.FUP>(mft, 23)(mft, 0x10000003, IntPtr.Zero);
    }

    static IntPtr Sample(uint size, out IntPtr buf) {
        IntPtr s; Com.Ok(Native.MFCreateSample(out s), "sample"); Com.Ok(Native.MFCreateMemoryBuffer(size, out buf), "buffer");
        Com.Fn<Com.FP>(s, 42)(s, buf); return s;
    }

    /// One frame in, one Annex-B frame out; null if the encoder failed.
    public byte[] Encode(IntPtr nv12, bool key, int qp) {
        if (key) Option("398c1b98-8353-475a-9ef2-8f265d260345", 19, 1);
        if (qp != lastQp) { Option("2cb5696b-23fb-4ce1-a0f9-ef5b90fd55ca", 21, (ulong)qp); lastQp = qp; }
        uint size = (uint)(w * h * 3 / 2); IntPtr buf, p, s = Sample(size, out buf);
        Com.Fn<Com.FLock>(buf, 3)(buf, out p, IntPtr.Zero, IntPtr.Zero);
        Native.memcpy(p, nv12, (UIntPtr)size);
        Com.Fn<Com.F0>(buf, 4)(buf); Com.Fn<Com.FU>(buf, 6)(buf, size);
        Com.Fn<Com.FL>(s, 36)(s, frame * 166667); Com.Fn<Com.FL>(s, 38)(s, 166667); frame++;
        int r = Com.Fn<Com.FUPU>(mft, 24)(mft, 0, s, 0);
        Com.Free(ref buf); Com.Free(ref s);
        if (r < 0) { Log.Line("ProcessInput 0x" + r.ToString("X8")); return null; }
        s = Sample(outSize, out buf);
        try {
            IntPtr* d = stackalloc IntPtr[4]; d[0] = IntPtr.Zero; d[1] = s; d[2] = d[3] = IntPtr.Zero; uint st;
            r = Com.Fn<Com.FOut>(mft, 25)(mft, 0, 1, d, out st);
            if (d[3] != IntPtr.Zero) Marshal.Release(d[3]);
            if (r < 0) { Log.Line("ProcessOutput 0x" + r.ToString("X8")); return null; }
            uint n; Com.Fn<Com.FoU>(buf, 5)(buf, out n);
            byte[] o = new byte[n];
            Com.Fn<Com.FLock>(buf, 3)(buf, out p, IntPtr.Zero, IntPtr.Zero); Marshal.Copy(p, o, 0, (int)n); Com.Fn<Com.F0>(buf, 4)(buf);
            return o;
        } finally { Com.Free(ref buf); Com.Free(ref s); }
    }
    public static bool IsKey(byte[] b) { for (int i = 0; i + 3 < b.Length && i < 4096; i++) if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 && (b[i + 3] & 31) == 5) return true; return false; }
    public void Dispose() { Com.Free(ref api); Com.Free(ref mft); }
}

static class Log { // only for finding faults: exists if someone creates the file
    static readonly string file = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "log.txt");
    static readonly bool on = File.Exists(file);
    public static void Line(string s) { if (on) lock (file) try { File.AppendAllText(file, DateTime.Now.ToString("HH:mm:ss.fff ") + s + "\r\n"); } catch (IOException) { } catch (UnauthorizedAccessException) { } }
}

// ---- keys: Linux key numbers (what the app sends, less 8) to PC scan codes; the first 83 are the same

static class Keys {
    static readonly Dictionary<int, int> map = new Dictionary<int, int> {
        { 86, 0x56 }, { 87, 0x57 }, { 88, 0x58 }, { 89, 0x73 }, { 92, 0x79 }, { 93, 0x70 }, { 94, 0x7B }, { 96, 0xE01C }, { 97, 0xE01D }, { 98, 0xE035 }, { 99, 0xE037 }, { 100, 0xE038 },
        { 102, 0xE047 }, { 103, 0xE048 }, { 104, 0xE049 }, { 105, 0xE04B }, { 106, 0xE04D }, { 107, 0xE04F }, { 108, 0xE050 }, { 109, 0xE051 }, { 110, 0xE052 }, { 111, 0xE053 },
        { 113, 0xE020 }, { 114, 0xE02E }, { 115, 0xE030 }, { 117, 0x59 }, { 124, 0x7D }, { 125, 0xE05B }, { 126, 0xE05C }, { 127, 0xE05D },
        { 163, 0xE019 }, { 164, 0xE022 }, { 165, 0xE010 }, { 183, 0x64 }, { 184, 0x65 }, { 185, 0x66 }, { 186, 0x67 }, { 187, 0x68 }, { 188, 0x69 }, { 189, 0x6A }, { 190, 0x6B } };
    public static int Scan(int k) { int s; return k >= 1 && k <= 83 ? k : map.TryGetValue(k, out s) ? s : 0; }
    public static bool Modifier(int k) { return k == 29 || k == 42 || k == 54 || k == 56 || k == 58 || k == 69 || k == 97 || k == 100 || k == 125 || k == 126; }
}

// ---- the screen

struct Rect {
    public int X, Y, W, H;
    public Rect(int x, int y, int w, int h) { X = x; Y = y; W = w; H = h; }
    public bool Same(Rect r) { return X == r.X && Y == r.Y && W == r.W && H == r.H; }
}
class Mon { public string Name; public Rect At; public bool Primary; public int Turned; }

/// One monitor through DXGI desktop duplication: the picture stays on the graphics card until something changed.
unsafe class Dup : IDisposable {
    IntPtr dev, ctx, dup, staging; public readonly Mon M;
    byte[] meta = new byte[65536];
    Dup(Mon m) { M = m; }

    public static Dup Open(Mon m) {
        Guid g = new Guid("770aae78-f26f-4dba-a829-253c83d1b387"); IntPtr f, a = IntPtr.Zero, o = IntPtr.Zero;
        Com.Ok(Native.CreateDXGIFactory1(ref g, out f), "DXGI");
        Dup d = new Dup(m);
        try {
            for (uint i = 0; Com.Fn<Com.FUoP>(f, 12)(f, i, out a) >= 0; i++, Com.Free(ref a))
                for (uint j = 0; Com.Fn<Com.FUoP>(a, 7)(a, j, out o) >= 0; j++, Com.Free(ref o)) {
                    Native.OUTPUT_DESC x; Com.Fn<Com.FOutput>(o, 7)(o, out x);
                    if (x.Name != m.Name) continue;
                    uint level;
                    Com.Ok(Native.D3D11CreateDevice(a, 0, IntPtr.Zero, 0x20, IntPtr.Zero, 0, 7, out d.dev, out level, out d.ctx), "D3D11");
                    IntPtr o1 = Com.Query(o, "00cddea8-939b-4b83-a340-a685226666cc");
                    try { Com.Ok(Com.Fn<Com.FPoP>(o1, 22)(o1, d.dev, out d.dup), "DuplicateOutput"); } finally { Com.Free(ref o1); }
                    uint* t = stackalloc uint[11];
                    t[0] = (uint)m.At.W; t[1] = (uint)m.At.H; t[2] = 1; t[3] = 1; t[4] = 87; t[5] = 1; t[6] = 0; t[7] = 3; t[8] = 0; t[9] = 0x20000; t[10] = 0; // BGRA, readable by us
                    Com.Ok(Com.Fn<Com.FTex>(d.dev, 5)(d.dev, t, IntPtr.Zero, out d.staging), "texture");
                    return d;
                }
            throw new Exception("no such output: " + m.Name);
        } catch { d.Dispose(); throw; }
        finally { Com.Free(ref o); Com.Free(ref a); Com.Free(ref f); }
    }

    /// Waits up to ms for a change and hands over the picture with the changed parts. False when nothing changed.
    public bool Grab(uint ms, Action<IntPtr, int, List<Rect>> take) {
        Native.FRAME_INFO i; IntPtr res;
        int r = Com.Fn<Com.FAcquire>(dup, 8)(dup, ms, out i, out res);
        if ((uint)r == 0x887A0027) return false; // nothing new
        Com.Ok(r, "AcquireNextFrame");
        List<Rect> changed = new List<Rect>();
        try {
            if (i.LastPresentTime == 0) return false; // only the pointer moved
            bool all = !Changes(changed, i.TotalMetadataBufferSize);
            if (all) { changed.Clear(); changed.Add(new Rect(0, 0, M.At.W, M.At.H)); }
            if (changed.Count == 0) return false;
            IntPtr tex = Com.Query(res, "6f15aaf2-d208-4e89-9ab4-489535d34f9c");
            Com.Fn<Com.FCopy>(ctx, 47)(ctx, staging, tex); Com.Free(ref tex);
        } finally { Com.Free(ref res); Com.Fn<Com.F0>(dup, 14)(dup); }
        Native.MAPPED p; Com.Ok(Com.Fn<Com.FMap>(ctx, 14)(ctx, staging, 0, 1, 0, out p), "Map");
        try { take(p.Data, (int)p.RowPitch, changed); } finally { Com.Fn<Com.FUnmap>(ctx, 15)(ctx, staging, 0); }
        return true;
    }
    bool Changes(List<Rect> o, uint size) {
        if (size == 0) return false;
        if (meta.Length < size) meta = new byte[size];
        uint n;
        fixed (byte* m = meta) {
            int* v = (int*)m;
            if (Com.Fn<Com.FRects>(dup, 10)(dup, (uint)meta.Length, m, out n) < 0) return false; // moved: source point, then where to
            for (int k = 0; k < n / 24; k++) o.Add(new Rect(v[k * 6 + 2], v[k * 6 + 3], v[k * 6 + 4] - v[k * 6 + 2], v[k * 6 + 5] - v[k * 6 + 3]));
            if (Com.Fn<Com.FRects>(dup, 9)(dup, (uint)meta.Length, m, out n) < 0) return false;
            for (int k = 0; k < n / 16; k++) o.Add(new Rect(v[k * 4], v[k * 4 + 1], v[k * 4 + 2] - v[k * 4], v[k * 4 + 3] - v[k * 4 + 1]));
        }
        return true;
    }
    public void Dispose() { Com.Free(ref dup); Com.Free(ref staging); Com.Free(ref ctx); Com.Free(ref dev); }
}

/// The slower way that always works: turned monitors, and drivers without duplication.
unsafe class Gdi : IDisposable {
    IntPtr dc, bmp, old; public IntPtr Bits; readonly Rect at;
    public Gdi(Rect r) {
        at = r; dc = Native.CreateCompatibleDC(IntPtr.Zero);
        bmp = Bitmap32(dc, r.W, r.H, out Bits); old = Native.SelectObject(dc, bmp);
    }
    public static IntPtr Bitmap32(IntPtr dc, int w, int h, out IntPtr bits) {
        int* b = stackalloc int[10]; for (int i = 0; i < 10; i++) b[i] = 0;
        b[0] = 40; b[1] = w; b[2] = -h; b[3] = 1 | 32 << 16;
        return Native.CreateDIBSection(dc, b, 0, out bits, IntPtr.Zero, 0);
    }
    public bool Grab() {
        IntPtr s = Native.GetDC(IntPtr.Zero);
        try { bool ok = Native.BitBlt(dc, 0, 0, at.W, at.H, s, at.X, at.Y, 0x40CC0020); Native.GdiFlush(); return ok; } finally { Native.ReleaseDC(IntPtr.Zero, s); }
    }
    public void Dispose() { Native.SelectObject(dc, old); Native.DeleteObject(bmp); Native.DeleteDC(dc); }
}

/// The sign-in screen and administrator prompts are desktops of their own; each thread that looks or types must move there.
static class Desk {
    [ThreadStatic] static string now; [ThreadStatic] static double looked;
    public static bool Follow(bool force = false) {
        if (!force && now != null && Flow.Now - looked < 0.2) return false;
        looked = Flow.Now;
        IntPtr d = Native.OpenInputDesktop(0, false, 0x2000000);
        if (d == IntPtr.Zero) return false;
        StringBuilder b = new StringBuilder(256); uint n; Native.GetUserObjectInformationW(d, 2, b, 512, out n);
        string name = b.ToString();
        if (name == now || !Native.SetThreadDesktop(d)) { Native.CloseDesktop(d); return false; }
        Log.Line("thread " + Thread.CurrentThread.ManagedThreadId + " on desktop " + name);
        now = name; return true; // the handle stays open: the thread uses it
    }
}

unsafe class Streamer {
    const int TILE = 64;
    readonly NamedPipeClientStream pipe;
    readonly Flow flow = new Flow();
    readonly AutoResetEvent wake = new AutoResetEvent(false);
    volatile bool running = true, wantKey = true, wantAudio = true, lossless = true, remake = true;
    volatile int quality = 70, maxFps = 60, maxKbps = 40000, wantMon = -1; int wantSize;

    List<Mon> mons = new List<Mon>(); Rect at; int tw, th, yw, yh;
    uint* pix; byte* nv12; bool[] dirty, soft; bool changed;
    List<Dup> dups = new List<Dup>(); Gdi gdi; double gdiSince; Encoder enc; int qpUp;

    public Streamer(string name) {
        if (name.Length != 32 || !name.All(Uri.IsHexDigit)) throw new Exception("bad name");
        pipe = new NamedPipeClientStream(".", "desklink-" + name, PipeDirection.InOut, PipeOptions.Asynchronous);
    }

    public void Run() {
        pipe.Connect(10000);
        Native.SetProcessDpiAwarenessContext((IntPtr)(-4)); // real pixels on every monitor
        Native.timeBeginPeriod(1);                          // or every short wait takes 16 ms
        Native.SetThreadExecutionState(0x80000003);         // the display stays on while someone watches
        Process.GetCurrentProcess().PriorityClass = ProcessPriorityClass.AboveNormal;
        AppDomain.CurrentDomain.UnhandledException += (s, e) => Log.Line("crash: " + e.ExceptionObject);
        Go(ReadLoop, false); Go(AudioLoop, false); Go(ClipLoop, false); Go(RepeatLoop, false);
        try { Loop(); }
        catch (Exception e) { Log.Line("" + e); Send('E', Encoding.UTF8.GetBytes(e.Message)); Thread.Sleep(200); }
        ReleaseAll();
    }
    public static void Go(ThreadStart f, bool sta) { Thread t = new Thread(f); t.IsBackground = true; if (sta) t.SetApartmentState(ApartmentState.STA); t.Start(); }

    // ---- messages

    readonly object outLock = new object();
    void Send(char type, byte[] body) { Send(type, body, body.Length, null, 0); }
    void Send(char type, byte[] a, int an, byte[] b, int bn) {
        byte[] h = new byte[5 + an]; Wire.P32(h, 0, (uint)(an + bn)); h[4] = (byte)type; Buffer.BlockCopy(a, 0, h, 5, an);
        lock (outLock) try { pipe.Write(h, 0, h.Length); if (bn > 0) pipe.Write(b, 0, bn); } catch (IOException) { Stop(); } catch (InvalidOperationException) { Stop(); }
    }
    void Stop() { running = false; wake.Set(); }
    static bool Fill(Stream s, byte[] b, int n) { int g = 0; while (g < n) { int r = s.Read(b, g, n - g); if (r <= 0) return false; g += r; } return true; }
    /// Hands over messages until the other side closes.
    public static void Read(Stream s, Action<char, byte[]> got) {
        byte[] h = new byte[5];
        try {
            while (Fill(s, h, 5)) {
                uint n = Wire.G32(h, 0); if (n > 64 << 20) break;
                byte[] b = new byte[n]; if (!Fill(s, b, (int)n)) break;
                got((char)h[4], b);
            }
        } catch (IOException) { } catch (InvalidOperationException) { }
    }
    public static void Write(Stream s, char type, byte[] b) {
        byte[] h = new byte[5]; Wire.P32(h, 0, (uint)b.Length); h[4] = (byte)type;
        try { s.Write(h, 0, 5); s.Write(b, 0, b.Length); } catch (IOException) { } catch (InvalidOperationException) { }
    }
    void ReadLoop() { Read(pipe, (t, b) => Message(t, b, b.Length)); ReleaseAll(); Stop(); }

    // The clipboard lives in a process of the signed-in user: Windows hides formats from the system account,
    // among them the mark of password managers, and the system should not be opening users' data anyway.
    readonly object clipLock = new object(); Stream clipPipe; char lateType; byte[] late;
    void ToClip(char type, byte[] b) { lock (clipLock) if (clipPipe != null) Write(clipPipe, type, b); else { lateType = type; late = b; } }
    void ClipLoop() { while (running) { try { ClipHelper(); } catch (Exception e) { Log.Line("clipboard: " + e.Message); } Thread.Sleep(1000); } }
    void ClipHelper() {
        IntPtr user; if (!Native.WTSQueryUserToken((uint)Process.GetCurrentProcess().SessionId, out user)) return; // nobody has signed in yet
        try {
            string name = Guid.NewGuid().ToString("N"); PipeSecurity sec = new PipeSecurity();
            using (WindowsIdentity w = new WindowsIdentity(user)) sec.AddAccessRule(new PipeAccessRule(w.User, PipeAccessRights.ReadWrite, AccessControlType.Allow));
            sec.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null), PipeAccessRights.FullControl, AccessControlType.Allow));
            using (NamedPipeServerStream p = new NamedPipeServerStream("desklink-" + name, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous, 1 << 16, 1 << 16, sec)) {
                Program.OnScreen(user, "clip " + name);
                IAsyncResult r = p.BeginWaitForConnection(null, null);
                if (!r.AsyncWaitHandle.WaitOne(10000)) throw new Exception("the helper didn't start");
                p.EndWaitForConnection(r);
                lock (clipLock) { clipPipe = p; if (late != null) Write(p, lateType, late); late = null; }
                try { Read(p, (t, b) => { if (t == 'T' || t == 'I') Send(t, b); }); } finally { lock (clipLock) clipPipe = null; }
            }
        } finally { Native.CloseHandle(user); }
    }

    void Message(char type, byte[] b, int n) {
        switch (type) {
        case 'a': if (n >= 4) { flow.Ack(Wire.G32(b, 0)); wake.Set(); } break;
        case 'm': if (n >= 4) Move(Wire.G16(b, 0), Wire.G16(b, 2)); break;
        case 'b': if (n >= 2) Button(b[0], b[1] != 0); break;
        case 'w': if (n >= 4) {
            int dx = Clamp((short)Wire.G16(b, 0), -20, 20), dy = Clamp((short)Wire.G16(b, 2), -20, 20);
            if (dy != 0) Mouse(0, 0, (uint)(dy * 120), 0x0800); if (dx != 0) Mouse(0, 0, (uint)(-dx * 120), 0x1000);
        } break;
        case 'k': if (n >= 3) Key(Wire.G16(b, 0) - 8, b[2] != 0); break;
        case 'x': ReleaseAll(); break;
        case 'u': for (int i = 0; i + 4 <= n; i += 4) TypeChar(Wire.G32(b, i)); break;
        case 't': case 'i': ToClip(type, b); break;
        case 'q': Send('Q', b); break;
        case 'K': wantKey = true; wake.Set(); break;
        case 'r': if (n >= 4) { Interlocked.Exchange(ref wantSize, (int)Wire.G32(b, 0)); wake.Set(); } break;
        case 'l': Desk.Follow(); if (!Native.LockWorkStation()) Log.Line("lock: " + Marshal.GetLastWin32Error()); break;
        case 'o': if (n >= 5) {
            int v = (int)Wire.G32(b, 1);
            switch (b[0]) {
            case 1: quality = Clamp(v, 0, 100); break;
            case 2: maxFps = Clamp(v, 5, 120); break;
            case 3: maxKbps = Clamp(v, 500, 200000); break;
            case 4: wantAudio = v != 0; break;
            case 5: wantMon = Clamp(v, -1, 15); remake = true; break;
            case 6: lossless = v != 0; break;
            }
            wake.Set();
        } break;
        }
    }
    static int Clamp(int v, int a, int b) { return Math.Max(a, Math.Min(b, v)); }

    // ---- setting up a picture

    static List<Mon> Monitors() {
        List<Mon> l = new List<Mon>();
        Native.EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, (IntPtr m, IntPtr dc, IntPtr r, IntPtr u) => {
            Native.MONITORINFOEX i = new Native.MONITORINFOEX(); i.cb = Marshal.SizeOf(i);
            if (Native.GetMonitorInfoW(m, ref i)) {
                Native.DEVMODE d = Native.DEVMODE.New(); Native.EnumDisplaySettingsW(i.Name, -1, ref d);
                l.Add(new Mon { Name = i.Name, At = new Rect(i.L, i.T, i.R - i.L, i.B - i.T), Primary = (i.flags & 1) != 0, Turned = d.dmDisplayOrientation });
            }
            return true;
        }, IntPtr.Zero);
        l.Sort((a, b) => a.Primary != b.Primary ? (a.Primary ? -1 : 1) : string.CompareOrdinal(a.Name, b.Name));
        return l;
    }
    static bool Same(List<Mon> a, List<Mon> b) { return a.Count == b.Count && !a.Where((m, i) => m.Name != b[i].Name || m.Turned != b[i].Turned || !m.At.Same(b[i].At)).Any(); }

    void Setup() {
        mons = Monitors();
        if (mons.Count == 0) throw new Exception("No monitor is connected to this PC.");
        Rect r = mons[0].At;
        if (wantMon >= 0 && wantMon < mons.Count) r = mons[wantMon].At;
        else {
            int x0 = mons.Min(m => m.At.X), y0 = mons.Min(m => m.At.Y); wantMon = -1;
            r = new Rect(x0, y0, mons.Max(m => m.At.X + m.At.W) - x0, mons.Max(m => m.At.Y + m.At.H) - y0);
        }
        CloseCapture(); if (enc != null) { enc.Dispose(); enc = null; }
        at = r; tw = (r.W + TILE - 1) / TILE; th = (r.H + TILE - 1) / TILE; yw = r.W + 1 & ~1; yh = r.H + 1 & ~1;
        Marshal.FreeHGlobal((IntPtr)pix); Marshal.FreeHGlobal((IntPtr)nv12);
        pix = (uint*)Zeroed((long)r.W * r.H * 4); nv12 = (byte*)Zeroed((long)yw * yh * 3 / 2);
        dirty = new bool[tw * th]; soft = new bool[tw * th]; qpUp = 0;
        enc = Encoder.TryOpen(yw, yh);
        byte[] s = new byte[4]; Wire.P16(s, 0, r.W); Wire.P16(s, 2, r.H); Send('S', s);
        Hello(); OpenCapture(false);
        for (int i = 0; i < dirty.Length; i++) dirty[i] = true;
        Parallel.For(0, th, ty => { for (int tx = 0; tx < tw; tx++) Yuv(tx, ty); });
        wantKey = true; lastCursor = IntPtr.Zero;
        Log.Line("screen " + r.W + "x" + r.H + " at " + r.X + "," + r.Y + ", " + (gdi != null ? "GDI" : "duplication") + ", encoder " + (enc != null));
    }
    static IntPtr Zeroed(long n) { IntPtr p = Marshal.AllocHGlobal((IntPtr)n); Native.memset(p, 0, (UIntPtr)(ulong)n); return p; }

    IEnumerable<Mon> Shown { get { return wantMon >= 0 ? new[] { mons[wantMon] } : (IEnumerable<Mon>)mons; } }
    void OpenCapture(bool noDup) {
        CloseCapture();
        if (!noDup && Shown.All(m => m.Turned == 0))
            try { foreach (Mon m in Shown) dups.Add(Dup.Open(m)); return; } catch (Exception e) { Log.Line("duplication: " + e.Message); CloseCapture(); }
        gdi = new Gdi(at); gdiSince = Flow.Now;
    }
    void CloseCapture() { foreach (Dup d in dups) d.Dispose(); dups.Clear(); if (gdi != null) { gdi.Dispose(); gdi = null; } }

    void Hello() {
        SortedSet<long> sizes = new SortedSet<long>(); Mon m = wantMon >= 0 ? mons[wantMon] : mons[0];
        Native.DEVMODE d = Native.DEVMODE.New();
        for (int i = 0; Native.EnumDisplaySettingsW(m.Name, i, ref d); i++) if (d.dmPelsWidth >= 800 && d.dmPelsHeight >= 600) sizes.Add((long)d.dmPelsWidth << 20 | (uint)d.dmPelsHeight);
        Send('H', Encoding.UTF8.GetBytes("{\"version\":2,\"display\":\"screen\",\"encoder\":\"" + (enc != null ? "Media Foundation" : "none") + "\",\"monitors\":["
            + string.Join(",", mons.Select(x => "[" + x.At.X + "," + x.At.Y + "," + x.At.W + "," + x.At.H + "]")) + "],\"modes\":["
            + string.Join(",", sizes.Reverse().Select(x => "[" + (x >> 20) + "," + (x & 0xfffff) + "]")) + "],\"anySize\":false,\"monitor\":" + wantMon + "}"));
    }

    void Resize(int w, int h) { // until the user signs out; Windows' own settings keep their size
        Mon m = wantMon >= 0 ? mons[wantMon] : mons[0]; Native.DEVMODE d = Native.DEVMODE.New(), best = d; bool found = false;
        for (int i = 0; Native.EnumDisplaySettingsW(m.Name, i, ref d); i++)
            if (d.dmPelsWidth == w && d.dmPelsHeight == h && d.dmBitsPerPel == 32 && (!found || d.dmDisplayFrequency > best.dmDisplayFrequency)) { best = d; found = true; }
        if (!found) return;
        best.dmFields = 0x5C0000; // width, height, bits, rate
        int r = Native.ChangeDisplaySettingsExW(m.Name, ref best, IntPtr.Zero, 0, IntPtr.Zero);
        Log.Line("resize " + w + "x" + h + ": " + r);
    }

    // ---- comparing and converting, only where Windows says something changed

    void Take(IntPtr src, int pitch, int ox, int oy, int ow, int oh, List<Rect> rects) {
        bool[] hit = new bool[tw * th];
        foreach (Rect r in rects) {
            int x0 = Math.Max(r.X, 0) + ox, y0 = Math.Max(r.Y, 0) + oy, x1 = Math.Min(r.X + r.W, ow) + ox, y1 = Math.Min(r.Y + r.H, oh) + oy;
            if (x1 <= x0 || y1 <= y0) continue;
            for (int ty = y0 / TILE; ty <= (y1 - 1) / TILE; ty++) for (int tx = x0 / TILE; tx <= (x1 - 1) / TILE; tx++) hit[ty * tw + tx] = true;
        }
        Parallel.For(0, th, ty => {
            for (int tx = 0; tx < tw; tx++) {
                if (!hit[ty * tw + tx]) continue;
                int x0 = Math.Max(tx * TILE, ox), x1 = Math.Min(Math.Min((tx + 1) * TILE, ox + ow), at.W);
                int y0 = Math.Max(ty * TILE, oy), y1 = Math.Min(Math.Min((ty + 1) * TILE, oy + oh), at.H);
                bool diff = false; int n = x1 - x0;
                for (int y = y0; y < y1; y++) {
                    uint* s = (uint*)((byte*)src + (long)(y - oy) * pitch) + (x0 - ox), d = pix + (long)y * at.W + x0;
                    int i = 0;
                    if (!diff) { for (; i + 1 < n; i += 2) if (*(ulong*)(s + i) != *(ulong*)(d + i)) { diff = true; break; } if (!diff && i < n && s[i] != d[i]) diff = true; }
                    if (diff) for (; i < n; i++) d[i] = s[i];
                }
                if (diff) { dirty[ty * tw + tx] = true; Yuv(tx, ty); changed = true; }
            }
        });
    }

    void Yuv(int tx, int ty) { // BT.709, video range
        int x0 = tx * TILE, y0 = ty * TILE, x1 = Math.Min(x0 + TILE, yw), y1 = Math.Min(y0 + TILE, yh), w = at.W, h = at.H;
        for (int y = y0; y < y1; y += 2) {
            uint* a = pix + (long)y * w, c = pix + (long)Math.Min(y + 1, h - 1) * w;
            byte* Y0 = nv12 + (long)y * yw, Y1 = Y0 + yw, U = nv12 + (long)yw * yh + (long)(y / 2) * yw;
            for (int x = x0; x < x1; x += 2) {
                int x2 = x + 1 < w ? x + 1 : x;
                uint p = a[x], q = a[x2], r = c[x], s = c[x2];
                int pr = (int)(p >> 16 & 255), pg = (int)(p >> 8 & 255), pb = (int)(p & 255), qr = (int)(q >> 16 & 255), qg = (int)(q >> 8 & 255), qb = (int)(q & 255);
                int rr = (int)(r >> 16 & 255), rg = (int)(r >> 8 & 255), rb = (int)(r & 255), sr = (int)(s >> 16 & 255), sg = (int)(s >> 8 & 255), sb = (int)(s & 255);
                Y0[x] = (byte)(11966 * pr + 40254 * pg + 4064 * pb + 1081344 >> 16); Y0[x + 1] = (byte)(11966 * qr + 40254 * qg + 4064 * qb + 1081344 >> 16);
                Y1[x] = (byte)(11966 * rr + 40254 * rg + 4064 * rb + 1081344 >> 16); Y1[x + 1] = (byte)(11966 * sr + 40254 * sg + 4064 * sb + 1081344 >> 16);
                int R = pr + qr + rr + sr, G = pg + qg + rg + sg, B = pb + qb + rb + sb;
                U[x] = (byte)(-6596 * R - 22189 * G + 28784 * B + 33685504 >> 18); U[x + 1] = (byte)(28784 * R - 26145 * G - 2639 * B + 33685504 >> 18);
            }
        }
    }

    // ---- sending

    int SendExact(int tx, int ty, int run) {
        int x = tx * TILE, y = ty * TILE, w = Math.Min(run * TILE, at.W - x), h = Math.Min(TILE, at.H - y);
        byte[] raw = new byte[w * h * 4];
        fixed (byte* o = raw) for (int r = 0; r < h; r++) { uint* d = (uint*)o + r * w, s = pix + (long)(y + r) * at.W + x; for (int c = 0; c < w; c++) d[c] = s[c] | 0xff000000u; }
        byte[] z = Wire.Zlib(raw, raw.Length), hd = new byte[12];
        Wire.P32(hd, 0, flow.Send(z.Length)); Wire.P16(hd, 4, x); Wire.P16(hd, 6, y); Wire.P16(hd, 8, w); Wire.P16(hd, 10, h);
        Send('L', hd, 12, z, z.Length);
        return z.Length;
    }
    int SendRuns(bool[] map, double until) { // until: time to look for new changes again
        int total = 0; double rate;
        for (int ty = 0; ty < th; ty++) for (int tx = 0; tx < tw; tx++) {
            if (!map[ty * tw + tx]) continue;
            int run = 0;
            while (run < 8 && tx + run < tw && map[ty * tw + tx + run]) { dirty[ty * tw + tx + run] = false; soft[ty * tw + tx + run] = false; run++; }
            total += SendExact(tx, ty, run); tx += run - 1;
            if (!flow.Open(out rate) || Flow.Now > until) return total;
        }
        return total;
    }

    void SendVideo(bool key, double rate) {
        if (key) for (int i = 0; i < dirty.Length; i++) dirty[i] = true;
        byte[] v = enc.Encode((IntPtr)nv12, key, Math.Min(36 - quality / 5 + qpUp, 48));
        if (v == null) { enc.Dispose(); enc = Encoder.TryOpen(yw, yh); wantKey = true; return; } // tiles stay dirty and go out next round
        double budget = Math.Min(rate * 0.8, maxKbps * 125.0) / Math.Min(maxFps, 60); // bytes a frame may take
        if (!key) { if (v.Length > budget * 1.3 && qpUp < 16) qpUp++; else if (v.Length < budget * 0.7 && qpUp > 0) qpUp--; }
        byte[] hd = new byte[8 + tw * th * 8]; int n = 0;
        for (int ty = 0; ty < th; ty++) for (int tx = 0; tx < tw; tx++) {
            int run = 0, i = ty * tw + tx;
            while (tx + run < tw && dirty[i + run]) { dirty[i + run] = false; soft[i + run] = true; run++; }
            if (run == 0) continue;
            int o = 8 + n++ * 8, x = tx * TILE, y = ty * TILE;
            Wire.P16(hd, o, x); Wire.P16(hd, o + 2, y); Wire.P16(hd, o + 4, Math.Min(run * TILE, at.W - x)); Wire.P16(hd, o + 6, Math.Min(TILE, at.H - y));
            tx += run;
        }
        Wire.P32(hd, 0, flow.Send(v.Length)); Wire.P16(hd, 4, n); hd[6] = (byte)(Encoder.IsKey(v) ? 1 : 0);
        Send('V', hd, 8 + n * 8, v, v.Length);
    }

    IntPtr lastCursor;
    void Cursor() {
        Native.CURSORINFO c = new Native.CURSORINFO(); c.cb = Marshal.SizeOf(c);
        if (!Native.GetCursorInfo(ref c) || c.flags != 1 || c.hCursor == lastCursor) return;
        lastCursor = c.hCursor;
        Native.ICONINFO i; if (!Native.GetIconInfo(c.hCursor, out i)) return;
        Native.BITMAP m = new Native.BITMAP(); Native.GetObjectW(i.color != IntPtr.Zero ? i.color : i.mask, Marshal.SizeOf(m), ref m);
        int w = m.Width, h = i.color != IntPtr.Zero ? m.Height : m.Height / 2;
        Native.DeleteObject(i.mask); if (i.color != IntPtr.Zero) Native.DeleteObject(i.color);
        if (w < 1 || h < 1 || w > 256 || h > 256) return;
        // Drawn on black and on white: what differs is transparent. Parts that invert the screen become black.
        IntPtr dc = Native.CreateCompatibleDC(IntPtr.Zero), bits, bmp = Gdi.Bitmap32(dc, w, h, out bits), old = Native.SelectObject(dc, bmp);
        byte[] o = new byte[8 + w * h * 4]; uint* p = (uint*)bits; uint[] onBlack = new uint[w * h];
        Native.memset(bits, 0, (UIntPtr)(uint)(w * h * 4)); Native.DrawIconEx(dc, 0, 0, c.hCursor, w, h, 0, IntPtr.Zero, 3); Native.GdiFlush();
        for (int k = 0; k < onBlack.Length; k++) onBlack[k] = p[k];
        Native.memset(bits, 255, (UIntPtr)(uint)(w * h * 4)); Native.DrawIconEx(dc, 0, 0, c.hCursor, w, h, 0, IntPtr.Zero, 3); Native.GdiFlush();
        for (int k = 0; k < onBlack.Length; k++) {
            int d = (int)(p[k] >> 8 & 255) - (int)(onBlack[k] >> 8 & 255), q = 8 + k * 4;
            if (d < 0) { o[q + 3] = 255; continue; }
            o[q] = (byte)(onBlack[k] >> 16); o[q + 1] = (byte)(onBlack[k] >> 8); o[q + 2] = (byte)onBlack[k]; o[q + 3] = (byte)(255 - d);
        }
        Native.SelectObject(dc, old); Native.DeleteObject(bmp); Native.DeleteDC(dc);
        Wire.P16(o, 0, w); Wire.P16(o, 2, h); Wire.P16(o, 4, Math.Min(i.x, w - 1)); Wire.P16(o, 6, Math.Min(i.y, h - 1));
        Send('C', o);
    }

    // ---- main loop

    void Loop() {
        Desk.Follow(true); Mouse(1, 0, 0, 1); Mouse(-1, 0, 0, 1); // wakes a sleeping display
        double next = 0, moved = 0, looked = 0, exactAt = Flow.Now, exactBytes = 0, rate; int fails = 0;
        while (running) {
            double t = Flow.Now;
            if (Desk.Follow()) remake |= dups.Count > 0 || gdi != null;
            if (t - looked > 0.25) { looked = t; if (!Same(mons, Monitors())) remake = true; if (gdi != null && t - gdiSince > 10) OpenCapture(false); }
            int ws = Interlocked.Exchange(ref wantSize, 0);
            if (ws != 0) { Resize(ws >> 16 & 0xffff, ws & 0xffff); remake |= !Same(mons, Monitors()); }
            if (remake) { remake = false; Setup(); looked = Flow.Now; }
            Cursor();
            if (!flow.Open(out rate)) { wake.WaitOne(50); continue; } // the link is full: an ack wakes us
            double wait = next - Flow.Now;
            if (wait > 0.0015) { Thread.Sleep((int)(wait * 1000)); continue; }

            int n = dirty.Count(x => x), left = soft.Count(x => x);
            uint ms = n > 0 || wantKey ? 0u : left > 0 && lossless ? 10u : 50u;
            changed = false;
            try {
                if (gdi != null) {
                    if (gdi.Grab()) Take(gdi.Bits, at.W * 4, 0, 0, at.W, at.H, new List<Rect> { new Rect(0, 0, at.W, at.H) });
                    if (!changed && ms > 0) Thread.Sleep(Math.Min((int)ms, 15));
                } else for (int i = 0; i < dups.Count; i++) {
                    Dup d = dups[i];
                    d.Grab(dups.Count == 1 ? ms : ms / (uint)dups.Count / 3, (p, pitch, r) => Take(p, pitch, d.M.At.X - at.X, d.M.At.Y - at.Y, d.M.At.W, d.M.At.H, r));
                }
                fails = 0;
            } catch (Exception e) { // lost: another desktop, size, driver or full-screen program took over
                Log.Line("capture: " + e.Message);
                Desk.Follow(true); if (!Same(mons, Monitors())) { remake = true; continue; }
                Thread.Sleep(50); OpenCapture(++fails > 20); continue;
            }

            t = Flow.Now; n = dirty.Count(x => x);
            exactBytes *= Math.Max(0, 1 - (t - exactAt)); exactAt = t; // roughly the last second
            bool key = wantKey && enc != null; wantKey = false;
            if (n > 0 || key) {
                moved = t; next = t + 1.0 / maxFps;
                if (enc == null || !key && lossless && n <= 16 && exactBytes < rate / 4) exactBytes += SendRuns(dirty, t + 0.25);
                else SendVideo(key, rate);
            } else if (lossless && t - moved > 0.12) SendRuns(soft, t + 0.012);
        }
        CloseCapture();
    }

    // ---- sound: whatever the PC plays, as 48 kHz 16-bit stereo ("P"). Windows has no Opus encoder, and 1.5 Mbit/s beats adding one

    void AudioLoop() {
        while (running) { try { if (wantAudio) Listen(); } catch (Exception e) { Log.Line("sound: " + e.Message); } Thread.Sleep(1000); }
    }
    static string DefaultDevice(IntPtr en, out IntPtr dev) {
        IntPtr s; if (Com.Fn<Com.FEndpoint>(en, 4)(en, 0, 0, out dev) < 0) return null;
        Com.Fn<Com.FoP>(dev, 5)(dev, out s); string id = Marshal.PtrToStringUni(s); Marshal.FreeCoTaskMem(s); return id;
    }
    void Listen() {
        Guid c = new Guid("BCDE0395-E52F-467C-8E3D-C4579291692E"), i = new Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), ac = new Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2"), cc = new Guid("C8ADBD64-E71E-48a0-A4DE-185C395CD317");
        IntPtr en = IntPtr.Zero, dev = IntPtr.Zero, cl = IntPtr.Zero, cap = IntPtr.Zero;
        try {
            Com.Ok(Native.CoCreateInstance(ref c, IntPtr.Zero, 23, ref i, out en), "sound devices");
            string id = DefaultDevice(en, out dev); if (id == null) return; // no speakers
            Com.Ok(Com.Fn<Com.FActivate>(dev, 3)(dev, ref ac, 23, IntPtr.Zero, out cl), "sound");
            byte* f = stackalloc byte[18]; *(ushort*)f = 1; *(ushort*)(f + 2) = 2; *(uint*)(f + 4) = 48000; *(uint*)(f + 8) = 192000; *(ushort*)(f + 12) = 4; *(ushort*)(f + 14) = 16; *(ushort*)(f + 16) = 0;
            Com.Ok(Com.Fn<Com.FAudioInit>(cl, 3)(cl, 0, 0x88020000, 2000000, 0, f, IntPtr.Zero), "loopback"); // loopback, converted to our format
            Com.Ok(Com.Fn<Com.FGoP>(cl, 14)(cl, ref cc, out cap), "capture"); Com.Ok(Com.Fn<Com.F0>(cl, 10)(cl), "start");
            Log.Line("sound from " + id);
            byte[] buf = new byte[3840]; int have = 0; double looked = Flow.Now; bool sounding = false; // 20 ms
            while (running && wantAudio) {
                uint n, fl; IntPtr d; int r;
                Com.Ok(r = Com.Fn<Com.FoU>(cap, 5)(cap, out n), "sound device");
                if (n == 0) {
                    Thread.Sleep(5);
                    if (Flow.Now - looked > 2) { looked = Flow.Now; IntPtr x; string now = DefaultDevice(en, out x); Com.Free(ref x); if (now != id) return; }
                    continue;
                }
                Com.Ok(Com.Fn<Com.FAudioGet>(cap, 3)(cap, out d, out n, out fl, IntPtr.Zero, IntPtr.Zero), "sound data");
                int bytes = (int)n * 4, at = 0;
                while (at < bytes) {
                    int k = Math.Min(bytes - at, buf.Length - have);
                    if ((fl & 2) != 0) Array.Clear(buf, have, k); else Marshal.Copy(d + at, buf, have, k);
                    have += k; at += k;
                    if (have < buf.Length) break;
                    have = 0; bool quiet = true; foreach (byte b in buf) if (b != 0) { quiet = false; break; }
                    if (!quiet || sounding) Send('P', buf);
                    sounding = !quiet;
                }
                Com.Fn<Com.FU>(cap, 4)(cap, n);
            }
        } finally { if (cl != IntPtr.Zero) Com.Fn<Com.F0>(cl, 11)(cl); Com.Free(ref cap); Com.Free(ref cl); Com.Free(ref dev); Com.Free(ref en); }
    }

    // ---- mouse and keyboard

    static readonly object inLock = new object();
    static void Inject(Native.INPUT i) {
        Desk.Follow();
        if (Native.SendInput(1, ref i, Marshal.SizeOf(i)) != 1) { Desk.Follow(true); Native.SendInput(1, ref i, Marshal.SizeOf(i)); }
    }
    static void Mouse(int x, int y, uint data, uint flags) { Native.INPUT i = new Native.INPUT(); i.u.mi.dx = x; i.u.mi.dy = y; i.u.mi.data = data; i.u.mi.flags = flags; Inject(i); }
    static void KeyIn(ushort vk, ushort scan, uint flags) { Native.INPUT i = new Native.INPUT(); i.type = 1; i.u.ki.vk = vk; i.u.ki.scan = scan; i.u.ki.flags = flags; Inject(i); }

    void Move(int x, int y) {
        int vx = Native.GetSystemMetrics(76), vy = Native.GetSystemMetrics(77), vw = Native.GetSystemMetrics(78), vh = Native.GetSystemMetrics(79);
        if (vw < 1 || vh < 1) return;
        x = at.X + Math.Min(x, at.W - 1) - vx; y = at.Y + Math.Min(y, at.H - 1) - vy;
        Mouse((int)((x * 65536L + 32768) / vw), (int)((y * 65536L + 32768) / vh), 0, 0xC001); // absolute, over all monitors; the middle of the pixel
    }
    readonly bool[] btn = new bool[10], down = new bool[256]; int repeat; double repeatAt;
    void Button(int b, bool on) {
        if (b < 1 || b > 9 || btn[b] == on) return;
        if (b == 1) Mouse(0, 0, 0, on ? 2u : 4u); else if (b == 2) Mouse(0, 0, 0, on ? 0x20u : 0x40u); else if (b == 3) Mouse(0, 0, 0, on ? 8u : 16u);
        else if (b >= 8) Mouse(0, 0, (uint)(b - 7), on ? 0x80u : 0x100u);
        btn[b] = on;
    }
    void Key(int k, bool on) {
        if (k < 1 || k > 247) return;
        lock (inLock) {
            if (down[k] == on) return;
            down[k] = on; Press(k, on);
            if (on && !Keys.Modifier(k)) { repeat = k; repeatAt = Flow.Now + 0.45; } else if (!on && repeat == k) repeat = 0;
        }
    }
    static void Press(int k, bool on) {
        uint up = on ? 0u : 2u;
        if (k == 119) KeyIn(0x13, 0, up); else if (k == 69) KeyIn(0x90, 0x45, up | 1); // Pause, Num Lock
        else { int s = Keys.Scan(k); if (s != 0) KeyIn(0, (ushort)(s & 0xff), 8 | up | (s > 0xff ? 1u : 0u)); }
    }
    void RepeatLoop() { // Windows leaves repeating to the keyboard, and there is none
        while (running) { lock (inLock) if (repeat != 0 && Flow.Now >= repeatAt) { Press(repeat, true); repeatAt = Flow.Now + 0.033; } Thread.Sleep(8); }
    }
    void ReleaseAll() { for (int i = 1; i < 248; i++) Key(i, false); for (int i = 1; i < 10; i++) Button(i, false); }
    static void TypeChar(uint u) {
        if (u == 10 || u == 13) { KeyIn(0x0D, 0x1C, 0); KeyIn(0x0D, 0x1C, 2); return; }
        if (u == 9) { KeyIn(9, 0x0F, 0); KeyIn(9, 0x0F, 2); return; }
        if (u < 32 || u > 0x10FFFF || u >= 0xD800 && u < 0xE000) return;
        foreach (char c in char.ConvertFromUtf32((int)u)) { KeyIn(0, c, 4); KeyIn(0, c, 6); }
        Thread.Sleep(2);
    }
}

// ---- clipboard: text and pictures, both ways

class Clip {
    readonly Action<char, byte[]> send; string seenText; int seenPicture; bool mine; // mine: the picture there came from the Mac
    Clip(Action<char, byte[]> send) { this.send = send; }
    public static void Main(string name) {
        NamedPipeClientStream p = new NamedPipeClientStream(".", "desklink-" + name, PipeDirection.InOut, PipeOptions.Asynchronous); p.Connect(10000);
        Clip c = new Clip((t, b) => Streamer.Write(p, t, b)); Streamer.Go(c.Run, true);
        Streamer.Read(p, (t, b) => { if (t == 't') c.Put(Encoding.UTF8.GetString(b), null); else if (t == 'i') c.Put(null, b); });
    }

    class Window : NativeWindow {
        public Action Changed;
        protected override void WndProc(ref Message m) { if (m.Msg == 0x031D) Changed(); base.WndProc(ref m); }
    }
    public void Run() {
        Window w = new Window(); w.CreateHandle(new CreateParams { Parent = (IntPtr)(-3) }); // a window for messages only
        System.Windows.Forms.Timer later = new System.Windows.Forms.Timer { Interval = 60 }; // programs often claim the clipboard twice
        later.Tick += (s, e) => { later.Stop(); try { Read(); } catch (Exception x) { Log.Line("clipboard: " + x.Message); } };
        w.Changed = () => { later.Stop(); later.Start(); };
        Native.Check(Native.AddClipboardFormatListener(w.Handle));
        using (Control c = new Control()) { c.CreateControl(); IntPtr h = c.Handle; ui = c; Application.Run(); }
        GC.KeepAlive(w); GC.KeepAlive(later);
    }
    Control ui;

    void Read() {
        foreach (string f in new[] { "ExcludeClipboardContentFromMonitorProcessing", "Clipboard Viewer Ignore" }) // password managers
            if (Native.IsClipboardFormatAvailable(Native.RegisterClipboardFormatW(f))) return;
        if (Native.IsClipboardFormatAvailable(13)) {
            string t = Clipboard.GetText().Replace("\r\n", "\n");
            if (t == "" || t == seenText) return;
            seenText = t; byte[] b = Encoding.UTF8.GetBytes(t); if (b.Length < 60 << 20) send('T', b);
        } else if (Native.IsClipboardFormatAvailable(8)) {
            using (Image i = Clipboard.GetImage()) using (MemoryStream m = new MemoryStream()) {
                if (i == null) return;
                if (mine) { mine = false; return; }
                i.Save(m, ImageFormat.Png); byte[] b = m.ToArray(); int h = Hash(b);
                if (h == seenPicture || b.Length >= 60 << 20) return;
                seenPicture = h; seenText = null; send('I', b);
            }
        }
    }
    static int Hash(byte[] b) { int h = 17; foreach (byte x in b) h = unchecked(h * 31 + x); return h; }

    public void Put(string text, byte[] png) {
        for (int i = 0; ui == null && i < 100; i++) Thread.Sleep(20);
        if (ui == null) return;
        ui.BeginInvoke((Action)(() => {
            try {
                if (text != null) { seenText = text.Replace("\r\n", "\n"); Clipboard.SetDataObject(seenText.Replace("\n", "\r\n"), true, 10, 50); }
                else using (MemoryStream m = new MemoryStream(png)) using (Bitmap b = new Bitmap(m)) { mine = true; Clipboard.SetDataObject(new Bitmap(b), true, 10, 50); }
            } catch (Exception x) { Log.Line("clipboard: " + x.Message); }
        }));
    }
}

static unsafe class Native {
    public static void Check(bool ok) { if (!ok) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()); }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct STARTUPINFO { public int cb; public string r, desktop, title; public int x, y, xs, ys, xc, yc, fill, flags; public short show, r2; public IntPtr r3, i, o, e; }
    [StructLayout(LayoutKind.Sequential)] public struct PROCESS_INFORMATION { public IntPtr process, thread; public int pid, tid; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct OUTPUT_DESC { [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Name; public int L, T, R, B, Attached, Rotation; public IntPtr Monitor; }
    [StructLayout(LayoutKind.Sequential)] public struct FRAME_INFO { public long LastPresentTime, LastMouseUpdateTime; public uint AccumulatedFrames; public int RectsCoalesced, ProtectedContentMaskedOut, X, Y, Visible; public uint TotalMetadataBufferSize, PointerShapeBufferSize; }
    [StructLayout(LayoutKind.Sequential)] public struct MAPPED { public IntPtr Data; public uint RowPitch, DepthPitch; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct MONITORINFOEX { public int cb, L, T, R, B, wl, wt, wr, wb, flags; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Name; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public ushort dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra; public uint dmFields; public int dmPositionX, dmPositionY, dmDisplayOrientation, dmDisplayFixedOutput;
        public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public ushort dmLogPixels; public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency, i1, i2, i3, i4, r1, r2, pw, ph;
        public static DEVMODE New() { DEVMODE d = new DEVMODE(); d.dmSize = (ushort)Marshal.SizeOf(typeof(DEVMODE)); return d; }
    }
    [StructLayout(LayoutKind.Sequential)] public struct CURSORINFO { public int cb, flags; public IntPtr hCursor; public int x, y; }
    [StructLayout(LayoutKind.Sequential)] public struct ICONINFO { public int icon, x, y; public IntPtr mask, color; }
    [StructLayout(LayoutKind.Sequential)] public struct BITMAP { public int Type, Width, Height, WidthBytes; public ushort Planes, BitsPixel; public IntPtr Bits; }
    [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx, dy; public uint data, flags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Sequential)] public struct KEYBDINPUT { public ushort vk, scan; public uint flags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Explicit)] public struct INPUTUNION { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }
    [StructLayout(LayoutKind.Sequential)] public struct INPUT { public int type; public INPUTUNION u; }
    public delegate bool MonitorProc(IntPtr m, IntPtr dc, IntPtr r, IntPtr u);

    [DllImport("kernel32")] public static extern uint WTSGetActiveConsoleSessionId();
    [DllImport("kernel32")] public static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32")] public static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32")] public static extern uint SetThreadExecutionState(uint f);
    [DllImport("wtsapi32", SetLastError = true)] public static extern bool WTSQuerySessionInformationW(IntPtr server, uint session, int what, out IntPtr buf, out int len);
    [DllImport("wtsapi32", SetLastError = true)] public static extern bool WTSQueryUserToken(uint session, out IntPtr t);
    [DllImport("wtsapi32")] public static extern void WTSFreeMemory(IntPtr p);
    [DllImport("advapi32", SetLastError = true)] public static extern bool OpenProcessToken(IntPtr p, uint access, out IntPtr t);
    [DllImport("advapi32", SetLastError = true)] public static extern bool DuplicateTokenEx(IntPtr t, uint access, IntPtr attr, int level, int type, out IntPtr d);
    [DllImport("advapi32", SetLastError = true)] public static extern bool SetTokenInformation(IntPtr t, int what, ref uint v, int len);
    [DllImport("advapi32", SetLastError = true, CharSet = CharSet.Unicode)] public static extern bool CreateProcessAsUserW(IntPtr t, string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string dir, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("user32", SetLastError = true)] public static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
    [DllImport("user32", SetLastError = true)] public static extern bool SetThreadDesktop(IntPtr d);
    [DllImport("user32")] public static extern bool CloseDesktop(IntPtr d);
    [DllImport("user32", CharSet = CharSet.Unicode)] public static extern bool GetUserObjectInformationW(IntPtr h, int what, StringBuilder b, int len, out uint need);
    [DllImport("user32")] public static extern bool SetProcessDpiAwarenessContext(IntPtr c);
    [DllImport("user32")] public static extern int GetSystemMetrics(int i);
    [DllImport("user32")] public static extern bool EnumDisplayMonitors(IntPtr dc, IntPtr r, MonitorProc f, IntPtr u);
    [DllImport("user32", CharSet = CharSet.Unicode)] public static extern bool GetMonitorInfoW(IntPtr m, ref MONITORINFOEX i);
    [DllImport("user32", CharSet = CharSet.Unicode)] public static extern bool EnumDisplaySettingsW(string dev, int i, ref DEVMODE d);
    [DllImport("user32", CharSet = CharSet.Unicode)] public static extern int ChangeDisplaySettingsExW(string dev, ref DEVMODE d, IntPtr w, uint flags, IntPtr p);
    [DllImport("user32", SetLastError = true)] public static extern uint SendInput(uint n, ref INPUT i, int size);
    [DllImport("user32", SetLastError = true)] public static extern bool LockWorkStation();
    [DllImport("user32")] public static extern bool GetCursorInfo(ref CURSORINFO c);
    [DllImport("user32")] public static extern bool GetIconInfo(IntPtr c, out ICONINFO i);
    [DllImport("user32")] public static extern bool DrawIconEx(IntPtr dc, int x, int y, IntPtr i, int w, int h, uint step, IntPtr brush, uint flags);
    [DllImport("user32", SetLastError = true)] public static extern bool AddClipboardFormatListener(IntPtr w);
    [DllImport("user32")] public static extern bool IsClipboardFormatAvailable(uint f);
    [DllImport("user32", CharSet = CharSet.Unicode)] public static extern uint RegisterClipboardFormatW(string name);
    [DllImport("user32")] public static extern IntPtr GetDC(IntPtr w);
    [DllImport("user32")] public static extern int ReleaseDC(IntPtr w, IntPtr dc);
    [DllImport("gdi32")] public static extern IntPtr CreateCompatibleDC(IntPtr dc);
    [DllImport("gdi32")] public static extern bool DeleteDC(IntPtr dc);
    [DllImport("gdi32")] public static extern IntPtr SelectObject(IntPtr dc, IntPtr o);
    [DllImport("gdi32")] public static extern bool DeleteObject(IntPtr o);
    [DllImport("gdi32")] public static extern bool GdiFlush();
    [DllImport("gdi32")] public static extern int GetObjectW(IntPtr o, int n, ref BITMAP b);
    [DllImport("gdi32")] public static extern IntPtr CreateDIBSection(IntPtr dc, int* info, uint use, out IntPtr bits, IntPtr sec, uint off);
    [DllImport("gdi32")] public static extern bool BitBlt(IntPtr d, int x, int y, int w, int h, IntPtr s, int sx, int sy, uint rop);
    [DllImport("dxgi")] public static extern int CreateDXGIFactory1(ref Guid g, out IntPtr f);
    [DllImport("d3d11")] public static extern int D3D11CreateDevice(IntPtr adapter, int type, IntPtr sw, uint flags, IntPtr levels, uint n, uint sdk, out IntPtr dev, out uint level, out IntPtr ctx);
    [DllImport("winmm")] public static extern uint timeBeginPeriod(uint ms);
    [DllImport("ole32")] public static extern int CoCreateInstance(ref Guid c, IntPtr outer, uint ctx, ref Guid i, out IntPtr o);
    [DllImport("mfplat")] public static extern int MFStartup(uint v, uint flags);
    [DllImport("mfplat")] public static extern int MFCreateMediaType(out IntPtr t);
    [DllImport("mfplat")] public static extern int MFCreateSample(out IntPtr s);
    [DllImport("mfplat")] public static extern int MFCreateMemoryBuffer(uint n, out IntPtr b);
    [DllImport("msvcrt", CallingConvention = CallingConvention.Cdecl)] public static extern IntPtr memcpy(IntPtr d, IntPtr s, UIntPtr n);
    [DllImport("msvcrt", CallingConvention = CallingConvention.Cdecl)] public static extern IntPtr memset(IntPtr d, int v, UIntPtr n);
}
