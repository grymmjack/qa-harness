// dpi.exe [PERCENT] - print (or set) the display scale of every active monitor, live.
// Undocumented DisplayConfig types -3 (get) / -4 (set), as Windows Settings uses them.
using System; using System.Runtime.InteropServices;
class Dpi {
  [DllImport("user32.dll")] static extern int GetDisplayConfigBufferSizes(uint f, out uint np, out uint nm);
  [DllImport("user32.dll")] static extern int QueryDisplayConfig(uint f, ref uint np, byte[] p, ref uint nm, byte[] m, IntPtr z);
  [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(byte[] pkt);
  [DllImport("user32.dll")] static extern int DisplayConfigSetDeviceInfo(byte[] pkt);
  static readonly int[] S = {100,125,150,175,200,225,250,300,350,400,450,500};
  static byte[] Hdr(int type, int size, byte[] path) {
    byte[] b = new byte[size];
    BitConverter.GetBytes(type).CopyTo(b,0); BitConverter.GetBytes(size).CopyTo(b,4);
    Array.Copy(path, 0, b, 8, 12);   // source adapterId (LUID) + source id
    return b;
  }
  static int Main(string[] a) {
    uint np, nm; GetDisplayConfigBufferSizes(2, out np, out nm);
    byte[] p = new byte[np*72], m = new byte[nm*64];
    int r = QueryDisplayConfig(2, ref np, p, ref nm, m, IntPtr.Zero); if (r != 0) { Console.WriteLine("query " + r); return 1; }
    for (int i = 0; i < np; i++) {
      byte[] path = new byte[12]; Array.Copy(p, i*72, path, 0, 12);
      byte[] g = Hdr(-3, 32, path); r = DisplayConfigGetDeviceInfo(g); if (r != 0) { Console.WriteLine("get " + r); continue; }
      int mn = BitConverter.ToInt32(g,20), cur = BitConverter.ToInt32(g,24), mx = BitConverter.ToInt32(g,28);
      int rec = -mn;   // recommended index: relative 0; minimum is index 0 (100%)
      int curIdx = rec + cur;
      Console.WriteLine("monitor " + i + ": " + S[curIdx] + "% (recommended " + S[rec] + "%, range " + S[0] + "-" + S[Math.Min(rec+mx, S.Length-1)] + "%)");
      if (a.Length > 0) {
        int want = Array.IndexOf(S, int.Parse(a[0])); if (want < 0) { Console.WriteLine("no such scale"); return 2; }
        byte[] s = Hdr(-4, 24, path); BitConverter.GetBytes(want - rec).CopyTo(s, 20);
        r = DisplayConfigSetDeviceInfo(s); Console.WriteLine("  set " + a[0] + "%: " + (r == 0 ? "ok" : "error " + r));
      }
    }
    return 0;
  }
}
