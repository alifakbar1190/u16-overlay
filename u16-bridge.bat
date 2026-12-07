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
      if (!km.Success) {
        var ok = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\nU16 Bridge aktif");
        s.Write(ok, 0, ok.Length); c.Close(); return;
      }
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
    var l = new TcpListener(IPAddress.Loopback, port);
    l.Start();
    new Thread(() => { while (true) { var c = l.AcceptTcpClient(); new Thread(() => Serve(c)) { IsBackground = true }.Start(); } }) { IsBackground = true }.Start();
    Console.WriteLine("U16 Bridge berjalan di ws://127.0.0.1:" + port + "  (jangan tutup jendela ini selama live)");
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
