@echo off
title U16 Bridge - jangan ditutup selama live
rem U16 Bridge: membaca controller (XInput) langsung dari Windows dan mengirimnya ke overlay
rem lewat ws://127.0.0.1:8765, sehingga overlay tetap membaca input walau window TEKKEN 8 sedang difokus.
rem Cukup double-click file ini sebelum live, lalu biarkan jendelanya terbuka.
powershell -NoProfile -ExecutionPolicy Bypass -Command "$s=[IO.File]::ReadAllText('%~f0'); iex ($s.Substring($s.IndexOf('#'+'PS_START')))"
pause
exit /b
#PS_START
$code = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

public static class U16Bridge {
  [StructLayout(LayoutKind.Sequential)] struct XGAMEPAD { public ushort wButtons; public byte bLeftTrigger; public byte bRightTrigger; public short sThumbLX, sThumbLY, sThumbRX, sThumbRY; }
  [StructLayout(LayoutKind.Sequential)] struct XSTATE { public uint dwPacketNumber; public XGAMEPAD Gamepad; }
  [DllImport("xinput1_4.dll")] static extern uint XInputGetState(uint idx, out XSTATE s);
  [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint p);

  static readonly List<NetworkStream> clients = new List<NetworkStream>();
  static readonly object lk = new object();
  static readonly Stopwatch sw = Stopwatch.StartNew();
  static volatile int curMask = 0;

  // nomor tombol mengikuti Gamepad API standar (sama dengan yang dibaca overlay)
  static int Map(XGAMEPAD g) {
    int b = g.wButtons, m = 0;
    if ((b & 0x1000) != 0) m |= 1 << 0;   // A
    if ((b & 0x2000) != 0) m |= 1 << 1;   // B
    if ((b & 0x4000) != 0) m |= 1 << 2;   // X
    if ((b & 0x8000) != 0) m |= 1 << 3;   // Y
    if ((b & 0x0100) != 0) m |= 1 << 4;   // LB
    if ((b & 0x0200) != 0) m |= 1 << 5;   // RB
    if (g.bLeftTrigger > 30) m |= 1 << 6; // LT
    if (g.bRightTrigger > 30) m |= 1 << 7;// RT
    if ((b & 0x0020) != 0) m |= 1 << 8;   // Back / Select
    if ((b & 0x0010) != 0) m |= 1 << 9;   // Start
    if ((b & 0x0040) != 0) m |= 1 << 10;  // L3
    if ((b & 0x0080) != 0) m |= 1 << 11;  // R3
    if ((b & 0x0001) != 0 || g.sThumbLY > 16000) m |= 1 << 12;  // atas
    if ((b & 0x0002) != 0 || g.sThumbLY < -16000) m |= 1 << 13; // bawah
    if ((b & 0x0004) != 0 || g.sThumbLX < -16000) m |= 1 << 14; // kiri
    if ((b & 0x0008) != 0 || g.sThumbLX > 16000) m |= 1 << 15;  // kanan
    return m;
  }

  static string Msg(int mask) {
    return "{\"t\":" + sw.Elapsed.TotalMilliseconds.ToString("F3", CultureInfo.InvariantCulture) + ",\"b\":" + mask + "}";
  }

  static void Send(NetworkStream s, string text) {
    byte[] p = Encoding.UTF8.GetBytes(text);
    byte[] f = new byte[2 + p.Length];
    f[0] = 0x81; f[1] = (byte)p.Length;   // pesan selalu < 126 byte
    Buffer.BlockCopy(p, 0, f, 2, p.Length);
    s.Write(f, 0, f.Length);
  }

  static void Broadcast(string text) {
    lock (lk) {
      for (int i = clients.Count - 1; i >= 0; i--) {
        try { Send(clients[i], text); } catch { clients.RemoveAt(i); }
      }
    }
  }

  // Halaman overlay ikut disajikan dari bridge (http://127.0.0.1:8765/), diambil dari GitHub Pages.
  // Dengan begitu overlay dan bridge berada di alamat yang sama, sehingga browser tidak memblokir koneksinya.
  const string SITE = "https://alifakbar1190.github.io/u16-overlay";
  static readonly Dictionary<string, Tuple<DateTime, byte[]>> cache = new Dictionary<string, Tuple<DateTime, byte[]>>();

  static void ServeHttp(NetworkStream s, string req) {
    string path = "/";
    var m = Regex.Match(req, "^GET\\s+(\\S+)");
    if (m.Success) path = m.Groups[1].Value;
    int qi = path.IndexOf('?'); if (qi >= 0) path = path.Substring(0, qi);
    if (path == "" || path == "/" || path == "/index.html") path = "/";
    string type = "application/octet-stream";
    string low = path.ToLowerInvariant();
    if (path == "/" || low.EndsWith(".html")) type = "text/html; charset=utf-8";
    else if (low.EndsWith(".gif")) type = "image/gif";
    else if (low.EndsWith(".png")) type = "image/png";
    else if (low.EndsWith(".jpg") || low.EndsWith(".jpeg")) type = "image/jpeg";
    else if (low.EndsWith(".css")) type = "text/css";
    else if (low.EndsWith(".js")) type = "text/javascript";
    else if (low.EndsWith(".ico")) { Reply(s, "404 Not Found", "text/plain", new byte[0]); return; }
    byte[] body = null;
    lock (cache) {
      Tuple<DateTime, byte[]> hit;
      if (cache.TryGetValue(path, out hit) && (DateTime.Now - hit.Item1).TotalMinutes < 5) body = hit.Item2;
    }
    if (body == null) {
      try {
        using (var wc = new WebClient()) {
          wc.Headers[HttpRequestHeader.CacheControl] = "no-cache";
          body = wc.DownloadData(SITE + path + "?nc=" + DateTime.Now.Ticks);
        }
        lock (cache) cache[path] = Tuple.Create(DateTime.Now, body);
      } catch (Exception e) {
        lock (cache) { Tuple<DateTime, byte[]> old; if (cache.TryGetValue(path, out old)) body = old.Item2; }
        if (body == null) { Reply(s, "502 Bad Gateway", "text/plain; charset=utf-8", Encoding.UTF8.GetBytes("Gagal mengambil overlay dari GitHub: " + e.Message)); return; }
      }
    }
    Reply(s, "200 OK", type, body);
  }

  static void Reply(NetworkStream s, string status, string type, byte[] body) {
    var head = Encoding.ASCII.GetBytes("HTTP/1.1 " + status + "\r\nContent-Type: " + type + "\r\nContent-Length: " + body.Length +
      "\r\nCache-Control: no-cache\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n");
    s.Write(head, 0, head.Length);
    if (body.Length > 0) s.Write(body, 0, body.Length);
    s.Flush();
  }

  static void Serve(TcpClient c) {
    NetworkStream s = null;
    try {
      c.NoDelay = true;
      s = c.GetStream();
      var buf = new byte[4096]; var sb = new StringBuilder();
      while (!sb.ToString().Contains("\r\n\r\n")) {
        int n = s.Read(buf, 0, buf.Length); if (n <= 0) { c.Close(); return; }
        sb.Append(Encoding.ASCII.GetString(buf, 0, n));
      }
      var km = Regex.Match(sb.ToString(), "Sec-WebSocket-Key:\\s*(\\S+)", RegexOptions.IgnoreCase);
      if (!km.Success) { ServeHttp(s, sb.ToString()); c.Close(); return; }
      string accept;
      using (var sha = SHA1.Create())
        accept = Convert.ToBase64String(sha.ComputeHash(Encoding.ASCII.GetBytes(km.Groups[1].Value + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")));
      var resp = Encoding.ASCII.GetBytes("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + accept + "\r\n\r\n");
      s.Write(resp, 0, resp.Length);
      lock (lk) { Send(s, Msg(curMask)); clients.Add(s); }
      Console.WriteLine("[" + DateTime.Now.ToString("HH:mm:ss") + "] Overlay tersambung");
      while (s.Read(buf, 0, buf.Length) > 0) { }   // tunggu sampai overlay menutup koneksi
    } catch { }
    lock (lk) { if (s != null) clients.Remove(s); }
    try { c.Close(); } catch { }
    Console.WriteLine("[" + DateTime.Now.ToString("HH:mm:ss") + "] Overlay terputus");
  }

  public static void Run(int port) {
    timeBeginPeriod(1);
    ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072;   // TLS 1.2 untuk GitHub
    // dengarkan di IPv4 dan IPv6 (localhost / localtest.me bisa mengarah ke ::1)
    var l = new TcpListener(IPAddress.Loopback, port);
    l.Start();
    new Thread(() => { while (true) { var c = l.AcceptTcpClient(); new Thread(() => Serve(c)) { IsBackground = true }.Start(); } }) { IsBackground = true }.Start();
    try {
      var l6 = new TcpListener(IPAddress.IPv6Loopback, port);
      l6.Start();
      new Thread(() => { while (true) { var c = l6.AcceptTcpClient(); new Thread(() => Serve(c)) { IsBackground = true }.Start(); } }) { IsBackground = true }.Start();
    } catch { }
    Console.WriteLine("U16 Bridge berjalan di ws://127.0.0.1:" + port + "  (jangan tutup jendela ini selama live)");
    Console.WriteLine("URL overlay untuk TikTok LIVE Studio:  http://localtest.me:" + port + "/");
    Console.WriteLine("  (atau http://127.0.0.1:" + port + "/ ; parameter tetap bisa ditambah, misal ?char=kazuya)");
    Console.WriteLine("Pastikan U16 dalam mode XInput.");
    int pad = -1, last = -1; long nextScan = 0;
    while (true) {
      XSTATE st; int mask = 0;
      if (pad >= 0 && XInputGetState((uint)pad, out st) == 0) {
        mask = Map(st.Gamepad);
      } else {
        if (pad >= 0) { Console.WriteLine("Controller terlepas, mencari lagi..."); pad = -1; }
        if (sw.ElapsedMilliseconds >= nextScan) {
          nextScan = sw.ElapsedMilliseconds + 1000;
          for (uint i = 0; i < 4; i++) if (XInputGetState(i, out st) == 0) { pad = (int)i; mask = Map(st.Gamepad); Console.WriteLine("Controller XInput #" + (i + 1) + " terdeteksi"); break; }
        }
      }
      if (mask != last) { last = mask; curMask = mask; Broadcast(Msg(mask)); }
      Thread.Sleep(1);
    }
  }
}
'@
Add-Type -TypeDefinition $code -Language CSharp
try { [U16Bridge]::Run(8765) } catch { Write-Host "Gagal menjalankan bridge: $($_.Exception.Message)" -ForegroundColor Red }
