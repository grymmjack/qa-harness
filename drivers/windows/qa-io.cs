// qa-io (Windows) - the qa-harness's OS input / window helper for Windows.
// Same command line as drivers/macos/qa-io.c; drivers/windows/driver.sh wraps it.
//
// Coordinates are PHYSICAL screen pixels (the process is DPI-aware), the same
// space as `capture`. Keys are xdotool keysym names; they are sent as SCAN codes
// (GLFW identifies keys by scan code - a VK-only event reaches it as "unknown").
//
//   qa-io move X Y | moverel DX DY | down B | up B | click B     (B: 1 left, 2 middle, 3 right, 8 back, 9 forward)
//   qa-io keydown K | keyup K | key COMBO | type TEXT | scroll up|down [N]
//   qa-io numlock on|off  set Num Lock; prints what it was (a keypad key only gives a
//                         character while it is on - its scan code arrives either way)
//   qa-io dialogs [PID]   visible message / error boxes (class #32770, a WerFault crash
//                         window, a console / Terminal window titled cmd.exe), not PID's:
//                         "hwnd<TAB>pid<TAB>exe<TAB>class<TAB>title"
//   qa-io close HWND      press its OK / close it (WM_COMMAND IDOK, then WM_CLOSE)
//   qa-io capture FILE.png [X Y W H]    (the primary screen, or that rectangle of it)
//   qa-io find PID TITLE | title H | bounds H (frame) | client H (client area) | activate H | front H | pid H
//   qa-io winclient PID TITLE           client rect of PID's window with TITLE (any pid if none)
//   qa-io sync FILE                     the first 4 uint32 of FILE (the app's frame record)
//   qa-io pxdiff A B [FUZZ%]            pixels whose largest RGB difference is over FUZZ
//   qa-io syncfile PATH                 (serve) key / click holds count the app's frames
//   qa-io seq TOKENS... | scale
//   qa-io serve [PARENT_PID]            run commands read from stdin, one a line (see Serve)
//
// Build (any Windows, .NET Framework 4):
//   C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe /nologo /optimize /out:qa-io.exe /r:System.Drawing.dll qa-io.cs
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

static class QaIo {
    // ── Win32 ────────────────────────────────────────────────────────────────
    [StructLayout(LayoutKind.Sequential)] struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Sequential)] struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Explicit)] struct INPUTU { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }
    [StructLayout(LayoutKind.Sequential)] struct INPUT { public uint type; public INPUTU u; }
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] struct POINT { public int X, Y; }
    delegate bool EnumProc(IntPtr h, IntPtr p);

    [DllImport("user32.dll")] static extern uint SendInput(uint n, INPUT[] i, int size);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int i);
    [DllImport("user32.dll")] static extern uint MapVirtualKey(uint code, uint type);
    [DllImport("user32.dll")] static extern short GetKeyState(int vk);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr p);
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr h, ref POINT p);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    [DllImport("shcore.dll")] static extern int SetProcessDpiAwareness(int v);
    [DllImport("user32.dll")] static extern uint GetDpiForSystem();
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int attr, out RECT r, int size);

    const uint INPUT_MOUSE = 0, INPUT_KEYBOARD = 1;
    const uint MOVE = 0x0001, LDOWN = 0x0002, LUP = 0x0004, RDOWN = 0x0008, RUP = 0x0010, MDOWN = 0x0020, MUP = 0x0040, XDOWN = 0x0080, XUP = 0x0100, WHEEL = 0x0800, ABSOLUTE = 0x8000, VIRTUALDESK = 0x4000;
    const uint KEYUP = 0x0002, SCANCODE = 0x0008, UNICODE = 0x0004, EXTENDED = 0x0001;

    static void Ms(int n) { Thread.Sleep(n); }
    // where a command's output goes: stdout, or the reply being built in serve mode
    static System.IO.TextWriter Out = Console.Out;

    // ── holds that count the app's frames ────────────────────────────────────
    // A key / button must be down while the app runs a frame (DRAW polls _KEYDOWN
    // once a frame). Fixed holds of 60-200 ms covered a 13 fps idle frame; with the
    // app's frame record (`syncfile PATH`, the harness's QA_SYNC_FILE) a hold ends
    // once the app has run N frames since the event was sent - SendInput has queued
    // it by then, so the second frame's event poll took it - and the old fixed time
    // is the cap. Without the record: the fixed time.
    static string SyncPath = null;
    static bool Frames(out uint f) {
        f = 0;
        if (SyncPath == null) return false;
        try {
            using (var s = new System.IO.FileStream(SyncPath, System.IO.FileMode.Open, System.IO.FileAccess.Read,
                                                   System.IO.FileShare.ReadWrite | System.IO.FileShare.Delete)) {
                var b = new byte[4]; if (s.Read(b, 0, 4) != 4) return false;
                f = BitConverter.ToUInt32(b, 0); return true;
            }
        } catch { return false; }
    }
    static void Hold(int frames, int capMs) {
        uint f0, f;
        if (!Frames(out f0)) { Ms(capMs); return; }
        var t = System.Diagnostics.Stopwatch.StartNew();
        while (t.ElapsedMilliseconds < capMs) {
            Ms(2);
            if (!Frames(out f) || f < f0 || f - f0 >= frames) return;   // (a lower count: a new app instance)
        }
    }
    static void Send(INPUT i) { SendInput(1, new[] { i }, Marshal.SizeOf(typeof(INPUT))); }

    // ── mouse ────────────────────────────────────────────────────────────────
    static void MoveTo(int x, int y) {
        // absolute move over the virtual desktop (normalised 0..65535), then pin the
        // exact pixel - SendInput rounds, SetCursorPos does not
        int vx = GetSystemMetrics(76), vy = GetSystemMetrics(77), vw = GetSystemMetrics(78), vh = GetSystemMetrics(79);
        var i = new INPUT { type = INPUT_MOUSE };
        i.u.mi.dx = (int)Math.Round((x - vx) * 65535.0 / Math.Max(1, vw - 1));
        i.u.mi.dy = (int)Math.Round((y - vy) * 65535.0 / Math.Max(1, vh - 1));
        i.u.mi.dwFlags = MOVE | ABSOLUTE | VIRTUALDESK;
        Send(i);
        SetCursorPos(x, y);
    }
    // B as xdotool numbers them: 1 left, 2 middle, 3 right, 8 back (XBUTTON1),
    // 9 forward (XBUTTON2). 8 / 9 used to fall through to the middle button.
    static void Button(int b, bool down) {
        var i = new INPUT { type = INPUT_MOUSE };
        if (b == 8 || b == 9) {
            i.u.mi.dwFlags = down ? XDOWN : XUP;
            i.u.mi.mouseData = (uint)(b == 8 ? 1 : 2);
        } else {
            i.u.mi.dwFlags = b == 1 ? (down ? LDOWN : LUP) : b == 3 ? (down ? RDOWN : RUP) : (down ? MDOWN : MUP);
        }
        Send(i);
    }
    static void Scroll(bool up, int n) {
        for (int k = 0; k < n; k++) {
            var i = new INPUT { type = INPUT_MOUSE }; i.u.mi.dwFlags = WHEEL; i.u.mi.mouseData = (uint)(up ? 120 : -120); Send(i); Ms(20);
        }
    }

    // ── keys ─────────────────────────────────────────────────────────────────
    static readonly Dictionary<string, int[]> Keys = new Dictionary<string, int[]>(StringComparer.Ordinal) {
        // name -> { vk, shift, extended }
        {"Return",new[]{0x0D,0,0}},{"Enter",new[]{0x0D,0,0}},{"Escape",new[]{0x1B,0,0}},{"BackSpace",new[]{0x08,0,0}},
        {"Tab",new[]{0x09,0,0}},{"space",new[]{0x20,0,0}},{"Delete",new[]{0x2E,0,1}},{"Insert",new[]{0x2D,0,1}},
        {"Home",new[]{0x24,0,1}},{"End",new[]{0x23,0,1}},{"Prior",new[]{0x21,0,1}},{"Page_Up",new[]{0x21,0,1}},
        {"Next",new[]{0x22,0,1}},{"Page_Down",new[]{0x22,0,1}},{"Left",new[]{0x25,0,1}},{"Up",new[]{0x26,0,1}},
        {"Right",new[]{0x27,0,1}},{"Down",new[]{0x28,0,1}},
        {"minus",new[]{0xBD,0,0}},{"equal",new[]{0xBB,0,0}},{"bracketleft",new[]{0xDB,0,0}},{"bracketright",new[]{0xDD,0,0}},
        {"backslash",new[]{0xDC,0,0}},{"semicolon",new[]{0xBA,0,0}},{"apostrophe",new[]{0xDE,0,0}},{"grave",new[]{0xC0,0,0}},
        {"comma",new[]{0xBC,0,0}},{"period",new[]{0xBE,0,0}},{"slash",new[]{0xBF,0,0}},
        {"question",new[]{0xBF,1,0}},{"greater",new[]{0xBE,1,0}},{"less",new[]{0xBC,1,0}},{"asterisk",new[]{0x38,1,0}},
        {"braceleft",new[]{0xDB,1,0}},{"braceright",new[]{0xDD,1,0}},{"numbersign",new[]{0x33,1,0}},{"plus",new[]{0xBB,1,0}},
        {"underscore",new[]{0xBD,1,0}},{"colon",new[]{0xBA,1,0}},{"quotedbl",new[]{0xDE,1,0}},{"exclam",new[]{0x31,1,0}},
        {"at",new[]{0x32,1,0}},{"dollar",new[]{0x34,1,0}},{"percent",new[]{0x35,1,0}},{"asciicircum",new[]{0x36,1,0}},
        {"ampersand",new[]{0x37,1,0}},{"parenleft",new[]{0x39,1,0}},{"parenright",new[]{0x30,1,0}},{"bar",new[]{0xDC,1,0}},
        {"asciitilde",new[]{0xC0,1,0}},
        // keypad: sent as scan codes, so GLFW sees KP_* whatever Num Lock says
        {"KP_0",new[]{0x60,0,0}},{"KP_1",new[]{0x61,0,0}},{"KP_2",new[]{0x62,0,0}},{"KP_3",new[]{0x63,0,0}},
        {"KP_4",new[]{0x64,0,0}},{"KP_5",new[]{0x65,0,0}},{"KP_6",new[]{0x66,0,0}},{"KP_7",new[]{0x67,0,0}},
        {"KP_8",new[]{0x68,0,0}},{"KP_9",new[]{0x69,0,0}},{"KP_Multiply",new[]{0x6A,0,0}},{"KP_Add",new[]{0x6B,0,0}},
        {"KP_Subtract",new[]{0x6D,0,0}},{"KP_Decimal",new[]{0x6E,0,0}},{"KP_Divide",new[]{0x6F,0,1}},
        {"KP_Enter",new[]{0x0D,0,1}},
        // the same keys by their names with Num Lock off
        {"KP_Insert",new[]{0x60,0,0}},{"KP_End",new[]{0x61,0,0}},{"KP_Down",new[]{0x62,0,0}},{"KP_Next",new[]{0x63,0,0}},
        {"KP_Left",new[]{0x64,0,0}},{"KP_Begin",new[]{0x65,0,0}},{"KP_Right",new[]{0x66,0,0}},{"KP_Home",new[]{0x67,0,0}},
        {"KP_Up",new[]{0x68,0,0}},{"KP_Prior",new[]{0x69,0,0}},{"KP_Delete",new[]{0x6E,0,0}},{"Num_Lock",new[]{0x90,0,0}},
    };
    static readonly Dictionary<string, int[]> Mods = new Dictionary<string, int[]>(StringComparer.OrdinalIgnoreCase) {
        {"ctrl",new[]{0xA2,0}},{"control",new[]{0xA2,0}},{"Control_L",new[]{0xA2,0}},
        {"shift",new[]{0xA0,0}},{"Shift_L",new[]{0xA0,0}},
        {"alt",new[]{0xA4,0}},{"Alt_L",new[]{0xA4,0}},
        {"super",new[]{0x5B,1}},{"Super_L",new[]{0x5B,1}},{"meta",new[]{0x5B,1}},{"cmd",new[]{0x5B,1}},
    };
    static bool Lookup(string n, out int vk, out bool shift, out bool ext) {
        vk = 0; shift = false; ext = false; int[] d;
        if (Mods.TryGetValue(n, out d)) { vk = d[0]; ext = d[1] == 1; return true; }
        if (Keys.TryGetValue(n, out d)) { vk = d[0]; shift = d[1] == 1; ext = d[2] == 1; return true; }
        if (n.Length == 1) {
            char c = n[0];
            if (c >= 'a' && c <= 'z') { vk = char.ToUpper(c); return true; }
            if (c >= 'A' && c <= 'Z') { vk = c; shift = true; return true; }
            if (c >= '0' && c <= '9') { vk = c; return true; }
        }
        if (n.Length >= 2 && (n[0] == 'F' || n[0] == 'f')) { int f; if (int.TryParse(n.Substring(1), out f) && f >= 1 && f <= 24) { vk = 0x70 + f - 1; return true; } }
        foreach (var kv in Keys) if (string.Equals(kv.Key, n, StringComparison.OrdinalIgnoreCase)) { vk = kv.Value[0]; shift = kv.Value[1] == 1; ext = kv.Value[2] == 1; return true; }
        return false;
    }
    static void SendVk(int vk, bool ext, bool down) {
        var i = new INPUT { type = INPUT_KEYBOARD };
        i.u.ki.wVk = (ushort)vk;
        i.u.ki.wScan = (ushort)MapVirtualKey((uint)vk, 0);
        i.u.ki.dwFlags = SCANCODE | (ext ? EXTENDED : 0) | (down ? 0 : KEYUP);
        Send(i);
    }
    static int KeyUpDown(string n, bool down) {
        int vk; bool shift, ext;
        if (!Lookup(n, out vk, out shift, out ext)) { Console.Error.WriteLine("qa-io: unknown key '" + n + "'"); return 2; }
        if (shift && down) { SendVk(0xA0, false, true); Ms(15); }
        SendVk(vk, ext, down);
        if (shift && !down) { Ms(15); SendVk(0xA0, false, false); }
        return 0;
    }
    // same timing as the X11 driver: hold each modifier ~60ms, the base 200ms
    // (frame-counted, capped at the X11 driver's timing: each modifier ~60 ms, the base 200 ms)
    static int KeyCombo(string combo) {
        var parts = combo.Split('+');
        if (parts.Length == 1) { int r = KeyUpDown(parts[0], true); Hold(2, 100); KeyUpDown(parts[0], false); Ms(50); return r; }
        for (int k = 0; k < parts.Length - 1; k++) { if (!Mods.ContainsKey(parts[k])) { Console.Error.WriteLine("qa-io: not a modifier '" + parts[k] + "'"); return 2; } KeyUpDown(parts[k], true); Hold(2, 60); }
        Hold(1, 60);
        int res = KeyUpDown(parts[parts.Length - 1], true); Hold(3, 200); KeyUpDown(parts[parts.Length - 1], false); Hold(1, 40);
        for (int k = parts.Length - 2; k >= 0; k--) KeyUpDown(parts[k], false);
        Ms(50);
        return res;
    }
    static int NumLock(bool on) {
        bool was = (GetKeyState(0x90) & 1) != 0;
        // by virtual key: as a scan code it is 0x45 WITHOUT the extended flag (E0 45 is no
        // key, and nothing was switched - thinkpad 2026-12-18)
        if (was != on) foreach (bool down in new[] { true, false }) {
            var i = new INPUT { type = INPUT_KEYBOARD };
            i.u.ki.wVk = 0x90; i.u.ki.wScan = 0x45; i.u.ki.dwFlags = EXTENDED | (down ? 0 : KEYUP);
            Send(i); Ms(40);
        }
        Out.WriteLine(was ? "on" : "off");
        return 0;
    }
    static void TypeText(string s) {
        foreach (char c in s) {
            foreach (bool down in new[] { true, false }) {
                var i = new INPUT { type = INPUT_KEYBOARD }; i.u.ki.wScan = c; i.u.ki.dwFlags = UNICODE | (down ? 0 : KEYUP); Send(i);
            }
            Ms(30);
        }
    }

    // ── windows ──────────────────────────────────────────────────────────────
    static string Title(IntPtr h) { var sb = new StringBuilder(512); GetWindowText(h, sb, 512); return sb.ToString(); }
    static IntPtr Find(uint pid, string title) {
        IntPtr hit = IntPtr.Zero;
        EnumWindows((h, p) => {
            if (!IsWindowVisible(h)) return true;
            uint wp; GetWindowThreadProcessId(h, out wp);
            if (pid != 0 && wp != pid) return true;
            string t = Title(h);
            if (t.Length == 0) return true;
            if (!string.IsNullOrEmpty(title) && t.IndexOf(title, StringComparison.Ordinal) < 0) return true;
            hit = h; return false;
        }, IntPtr.Zero);
        return hit;
    }
    // A box nobody asked for - Windows' "Application Error" (a process that could not
    // start: 0xc0000142 after hours of launches), a crash reporter, an app's own message
    // box left up - sits over the desktop and takes every click a test sends, so each
    // test after it fails "action had no effect" (thinkpad 2026-12-15, ~40 tests).
    static string ClassOf(IntPtr h) { var sb = new StringBuilder(256); GetClassName(h, sb, 256); return sb.ToString(); }
    [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool QueryFullProcessImageName(IntPtr h, int flags, StringBuilder s, ref int n);
    // (Process.GetProcessById().ProcessName lists every process each call: ~290 ms a scan)
    static string ExeOf(uint pid) {
        IntPtr h = OpenProcess(0x1000, false, pid);   // PROCESS_QUERY_LIMITED_INFORMATION
        if (h == IntPtr.Zero) return "?";
        try {
            var sb = new StringBuilder(1024); int n = sb.Capacity;
            if (!QueryFullProcessImageName(h, 0, sb, ref n)) return "?";
            return System.IO.Path.GetFileNameWithoutExtension(sb.ToString());
        } finally { CloseHandle(h); }
    }
    static int Dialogs(uint skip) {
        var lines = new List<string>();
        EnumWindows((h, p) => {
            if (!IsWindowVisible(h)) return true;
            uint wp; GetWindowThreadProcessId(h, out wp);
            if (skip != 0 && wp == skip) return true;
            string cls = ClassOf(h), exe = ExeOf(wp);
            // ... or a console / Terminal window an app's shell command left up: when cmd.exe
            // cannot start, Windows Terminal keeps its window open with the error (thinkpad
            // 2026-12-15, DRAW's font scan)
            bool console = (cls == "ConsoleWindowClass" || cls == "CASCADIA_HOSTING_WINDOW_CLASS")
                           && Title(h).IndexOf("cmd.exe", StringComparison.OrdinalIgnoreCase) >= 0;
            bool box = cls == "#32770" || exe.Equals("WerFault", StringComparison.OrdinalIgnoreCase) || console;
            if (!box) return true;
            RECT r; GetWindowRect(h, out r);
            if (r.R - r.L < 40 || r.B - r.T < 20) return true;   // a hidden helper, not a box
            lines.Add(h.ToInt64() + "\t" + wp + "\t" + exe + "\t" + cls + "\t" + Title(h));
            return true;
        }, IntPtr.Zero);
        foreach (var l in lines) Out.WriteLine(l);
        return lines.Count > 0 ? 0 : 1;
    }
    static int Close(IntPtr h) {
        if (!IsWindow(h)) return 0;
        PostMessage(h, 0x0111, (IntPtr)1, IntPtr.Zero);   // WM_COMMAND IDOK: a message box's OK
        Ms(300);
        if (IsWindow(h) && IsWindowVisible(h)) { PostMessage(h, 0x0010, IntPtr.Zero, IntPtr.Zero); Ms(300); }   // WM_CLOSE
        return IsWindow(h) && IsWindowVisible(h) ? 1 : 0;
    }

    static void Activate(IntPtr h) {
        if (IsIconic(h)) ShowWindow(h, 9);
        // Already in front: nothing to do. The harness activates before EVERY input,
        // and the Alt tap below reached the app each time - DRAW's Rebind Key box
        // caught it in place of the F9 a test had just pressed (2026-12-09).
        if (GetForegroundWindow() == h) return;
        // the foreground lock lets a process take the foreground after it sent input
        SendVk(0xA4, false, true); SendVk(0xA4, false, false);
        SetForegroundWindow(h);
        Ms(80);
    }

    // the primary screen, or a rectangle of it: a region straight from the screen
    // saves encoding a whole 4K PNG and an ImageMagick crop (~0.8 s a snap)
    static void Capture(string file, int x, int y, int w, int h) {
        if (w <= 0 || h <= 0) { x = 0; y = 0; w = GetSystemMetrics(0); h = GetSystemMetrics(1); }
        // 24 bit: an alpha channel counts in ImageMagick's %[fx:mean] (layer-thumbnails read 63% for 25%)
        using (var bmp = new Bitmap(w, h, PixelFormat.Format24bppRgb))
        using (var g = Graphics.FromImage(bmp)) {
            g.CopyFromScreen(x, y, 0, 0, new Size(w, h), CopyPixelOperation.SourceCopy);
            bmp.Save(file, ImageFormat.Png);
        }
    }
    // pixels of A and B whose largest RGB difference is over FUZZ percent - what
    // core/assert.sh qa_px_diff asks ImageMagick (3 magick runs, ~370 ms here); a
    // size mismatch or an unreadable file is 99999, as there
    static int PxDiff(string fa, string fb, double fuzz) {
        long n = 0;
        try {
            using (var a = new Bitmap(fa)) using (var b = new Bitmap(fb)) {
                if (a.Width != b.Width || a.Height != b.Height) { Out.WriteLine("99999"); return 0; }
                var r = new Rectangle(0, 0, a.Width, a.Height);
                var da = a.LockBits(r, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
                var db = b.LockBits(r, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
                try {
                    int stride = da.Stride, len = stride * a.Height;
                    var pa = new byte[len]; var pb = new byte[Math.Abs(db.Stride) * b.Height];
                    Marshal.Copy(da.Scan0, pa, 0, len); Marshal.Copy(db.Scan0, pb, 0, pb.Length);
                    double lim = fuzz / 100.0 * 255.0;
                    for (int y = 0; y < a.Height; y++) {
                        int o = y * stride;
                        for (int x = 0; x < a.Width; x++, o += 4) {
                            int d0 = Math.Abs(pa[o] - pb[o]), d1 = Math.Abs(pa[o + 1] - pb[o + 1]), d2 = Math.Abs(pa[o + 2] - pb[o + 2]);
                            int m = d0 > d1 ? d0 : d1; if (d2 > m) m = d2;
                            if (m > lim) n++;
                        }
                    }
                } finally { a.UnlockBits(da); b.UnlockBits(db); }
            }
        } catch { Out.WriteLine("99999"); return 0; }
        Out.WriteLine(n);
        return 0;
    }
    static string ClientRect(IntPtr h) {
        RECT r; POINT o = new POINT();
        GetClientRect(h, out r); ClientToScreen(h, ref o);
        return o.X + " " + o.Y + " " + (r.R - r.L) + " " + (r.B - r.T);
    }
    // the app's frame record (core/input.sh qa_settle): 4 little-endian uint32 - read
    // here, a call to `od` a poll cost ~35 ms under Git Bash
    static int SyncRead(string file) {
        try {
            using (var f = new System.IO.FileStream(file, System.IO.FileMode.Open, System.IO.FileAccess.Read,
                                                   System.IO.FileShare.ReadWrite | System.IO.FileShare.Delete)) {
                var b = new byte[16]; int n = 0, k;
                while (n < 16 && (k = f.Read(b, n, 16 - n)) > 0) n += k;
                if (n < 16) return 1;
                Out.WriteLine(BitConverter.ToUInt32(b, 0) + " " + BitConverter.ToUInt32(b, 4) + " " + BitConverter.ToUInt32(b, 8) + " " + BitConverter.ToUInt32(b, 12));
                return 0;
            }
        } catch { return 1; }
    }

    static int Seq(string[] a, int s) {
        for (int k = s; k < a.Length; ) {
            string t = a[k];
            if (t == "move" && k + 2 < a.Length) { MoveTo(int.Parse(a[k + 1]), int.Parse(a[k + 2])); k += 3; }
            else if (t == "moverel" && k + 2 < a.Length) { POINT p; GetCursorPos(out p); MoveTo(p.X + int.Parse(a[k + 1]), p.Y + int.Parse(a[k + 2])); k += 3; }
            else if (t == "down" && k + 1 < a.Length) { Button(int.Parse(a[k + 1]), true); k += 2; }
            else if (t == "up" && k + 1 < a.Length) { Button(int.Parse(a[k + 1]), false); k += 2; }
            else if (t == "key" && k + 1 < a.Length) { KeyCombo(a[k + 1]); k += 2; }
            else if (t == "keydown" && k + 1 < a.Length) { KeyUpDown(a[k + 1], true); k += 2; }
            else if (t == "keyup" && k + 1 < a.Length) { KeyUpDown(a[k + 1], false); k += 2; }
            else if (t == "sleep" && k + 1 < a.Length) { Ms(int.Parse(a[k + 1])); k += 2; }
            else { Console.Error.WriteLine("qa-io seq: bad token '" + t + "'"); return 2; }
            Ms(8);
        }
        return 0;
    }

    static int Main(string[] a) {
        try { SetProcessDpiAwareness(2); } catch { SetProcessDPIAware(); }
        if (a.Length < 1) { Console.Error.WriteLine("usage: qa-io CMD ... (see the header)"); return 2; }
        if (a[0] == "serve") return Serve(a.Length > 1 ? a[1] : "");
        return Run(a);
    }

    // ── serve ────────────────────────────────────────────────────────────────
    // Starting qa-io.exe costs ~90 ms (and Git Bash's fork as much again); a test
    // makes hundreds of calls. `qa-io serve` stays up for the whole run as a bash
    // coprocess (drivers/windows/driver.sh _io): a request is one line,
    //   ID<TAB>CMD<TAB>ARG...      (\\ \t \n \r escaped in each field)
    // and the reply is the command's output lines, then "\x1e ID RC". A client that
    // was killed mid-request leaves its reply unread: the next client skips replies
    // that are not its own ID. Ends at EOF on stdin, or when PARENT_PID (the
    // runner's Windows pid) has gone - an app the runner started inherits the pipe,
    // so the EOF alone can come late.
    static string Unescape(string f) {
        if (f.IndexOf('\\') < 0) return f;
        var sb = new StringBuilder(f.Length);
        for (int k = 0; k < f.Length; k++) {
            char ch = f[k];
            if (ch == '\\' && k + 1 < f.Length) {
                char n = f[++k];
                sb.Append(n == 't' ? '\t' : n == 'n' ? '\n' : n == 'r' ? '\r' : n);
            } else sb.Append(ch);
        }
        return sb.ToString();
    }
    static int Serve(string parent) {
        int ppid;
        if (int.TryParse(parent, out ppid) && ppid > 0) {
            var w = new Thread(() => {
                try { using (var pp = System.Diagnostics.Process.GetProcessById(ppid)) pp.WaitForExit(); } catch { }
                Environment.Exit(0);
            });
            w.IsBackground = true; w.Start();
        }
        var utf8 = new UTF8Encoding(false);
        var inp = new System.IO.StreamReader(Console.OpenStandardInput(), utf8);
        var outp = new System.IO.StreamWriter(Console.OpenStandardOutput(), utf8);
        outp.NewLine = "\n"; outp.AutoFlush = false;
        // QA_IO_TIMES=FILE: one "CMD<TAB>ms" line a request (where a run's time goes)
        string times = Environment.GetEnvironmentVariable("QA_IO_TIMES");
        System.IO.StreamWriter tlog = null;
        if (!string.IsNullOrEmpty(times)) try { tlog = new System.IO.StreamWriter(times, true, utf8); tlog.AutoFlush = true; } catch { }
        var clock = new System.Diagnostics.Stopwatch();
        string line;
        while ((line = inp.ReadLine()) != null) {
            line = line.TrimEnd('\r');
            if (line.Length == 0) continue;
            var f = line.Split('\t');
            string id = f[0];
            var args = new string[f.Length - 1];
            for (int k = 1; k < f.Length; k++) args[k - 1] = Unescape(f[k]);
            var sw = new System.IO.StringWriter(); sw.NewLine = "\n";
            Out = sw;
            clock.Restart();
            int rc = args.Length == 0 ? 2 : Run(args);
            if (tlog != null) tlog.WriteLine((args.Length > 0 ? (args[0] == "seq" && args.Length > 1 ? "seq " + args[1] : args[0]) : "") + "\t" + clock.Elapsed.TotalMilliseconds.ToString("0.0", System.Globalization.CultureInfo.InvariantCulture));
            Out = Console.Out;
            outp.Write(sw.ToString());
            outp.Write("\x1e" + id + " " + rc + "\n");
            outp.Flush();
        }
        return 0;
    }

    static int Run(string[] a) {
        string c = a[0];
        try {
            switch (c) {
                case "scale": Out.WriteLine((GetDpiForSystem() / 96.0).ToString(System.Globalization.CultureInfo.InvariantCulture)); return 0;
                case "move": MoveTo(int.Parse(a[1]), int.Parse(a[2])); return 0;
                case "moverel": { POINT p; GetCursorPos(out p); MoveTo(p.X + int.Parse(a[1]), p.Y + int.Parse(a[2])); return 0; }
                case "down": Button(int.Parse(a[1]), true); return 0;
                case "up": Button(int.Parse(a[1]), false); return 0;
                case "click": Button(int.Parse(a[1]), true); Hold(2, 120); Button(int.Parse(a[1]), false); return 0;  // held across a frame: with a slow frame (a 120 ms probe loop) one drain took a 30 ms press + release together and the click was lost
                case "keydown": return KeyUpDown(a[1], true);
                case "keyup": return KeyUpDown(a[1], false);
                case "key": return KeyCombo(a[1]);
                case "numlock": return NumLock(a[1] == "on");
                case "type": TypeText(a[1]); return 0;
                case "scroll": Scroll(a[1] == "up", a.Length > 2 ? int.Parse(a[2]) : 1); return 0;
                case "capture": if (a.Length >= 6) Capture(a[1], int.Parse(a[2]), int.Parse(a[3]), int.Parse(a[4]), int.Parse(a[5])); else Capture(a[1], 0, 0, 0, 0); return 0;
                case "sync": return SyncRead(a[1]);
                case "pxdiff": return PxDiff(a[1], a[2], a.Length > 3 && a[3].Length > 0 ? double.Parse(a[3].TrimEnd('%'), System.Globalization.CultureInfo.InvariantCulture) : 0);
                case "syncfile": SyncPath = a.Length > 1 && a[1].Length > 0 ? a[1] : null; return 0;   // (serve: for the holds)
                case "winclient": {   // find + client in one call
                    uint pid = 0; if (a[1].Length > 0) uint.TryParse(a[1], out pid);
                    string t = a.Length > 2 ? a[2] : "";
                    IntPtr h = pid != 0 ? Find(pid, t) : IntPtr.Zero;
                    if (h == IntPtr.Zero) h = Find(0, t);
                    if (h == IntPtr.Zero) return 1;
                    Out.WriteLine(ClientRect(h)); return 0;
                }
                case "find": { uint pid = 0; if (a[1].Length > 0) pid = uint.Parse(a[1]); IntPtr h = Find(pid, a.Length > 2 ? a[2] : ""); if (h == IntPtr.Zero) return 1; Out.WriteLine(h.ToInt64()); return 0; }
                case "title": { IntPtr h = new IntPtr(long.Parse(a[1])); if (!IsWindow(h)) return 1; Out.WriteLine(Title(h)); return 0; }
                case "pid": { IntPtr h = new IntPtr(long.Parse(a[1])); if (!IsWindow(h)) return 1; uint p; GetWindowThreadProcessId(h, out p); Out.WriteLine(p); return 0; }
                case "bounds": {
                    IntPtr h = new IntPtr(long.Parse(a[1])); RECT r;
                    if (!IsWindow(h)) { Out.WriteLine("0 0 0 0"); return 1; }
                    if (DwmGetWindowAttribute(h, 9, out r, Marshal.SizeOf(typeof(RECT))) != 0) GetWindowRect(h, out r);  // 9 = extended frame bounds (no shadow)
                    Out.WriteLine(r.L + " " + r.T + " " + (r.R - r.L) + " " + (r.B - r.T)); return 0;
                }
                case "client": {
                    IntPtr h = new IntPtr(long.Parse(a[1]));
                    if (!IsWindow(h)) { Out.WriteLine("0 0 0 0"); return 1; }
                    Out.WriteLine(ClientRect(h)); return 0;
                }
                case "dialogs": return Dialogs(a.Length > 1 && a[1].Length > 0 ? uint.Parse(a[1]) : 0);
                case "close": return Close(new IntPtr(long.Parse(a[1])));
                case "front": { IntPtr h = new IntPtr(long.Parse(a[1])); return IsWindow(h) && GetForegroundWindow() == h ? 0 : 1; }
                case "activate": { IntPtr h = new IntPtr(long.Parse(a[1])); if (!IsWindow(h)) return 1; Activate(h); return 0; }
                case "seq": return Seq(a, 1);
            }
        } catch (Exception e) { Console.Error.WriteLine("qa-io: " + e.Message); return 2; }
        Console.Error.WriteLine("qa-io: unknown command '" + c + "'");
        return 2;
    }
}
