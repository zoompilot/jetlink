// A stand-in for jetlink-server.exe: the same command line, sign-in and event
// stream, with no model, no GPU and no USB. JETLINK_FAKE picks what it does:
//   (unset)  a tour of every state, then a crash
//   serve    frames on time        freeze   frames stop after 2 s
//   deaf     serve, but ignores Ctrl+C
//   unplug   serve, and the comma goes after 3 s
//   network  serve, with the comma on the network cable
//   models   serve, and the model changes after 8 s and 16 s; the list does not have the last
//   first    no model until it is asked to prepare one: downloads it, prepares it, then serve
//   nomodel  first, but it knows no model; broken: first, but the download fails
// It has the list of models in the tour, "models", "first" and "broken", else no network for it.
using System;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

static class FakeServer {
  static readonly DateTime started = DateTime.UtcNow;
  static readonly string mode = Environment.GetEnvironmentVariable("JETLINK_FAKE") ?? "tour";
  static readonly string cookie = "jetlink_session=" + Guid.NewGuid().ToString("N");
  static string password;
  static volatile int catalogs;
  static volatile string prepared;
  static DateTime preparedAt;

  static int Main(string[] args) {
    string file = Option(args, "--file"), auth = Option(args, "--web-auth");
    if (args[0] == "web-password") {
      string made = Guid.NewGuid().ToString("N").Substring(0, 12);
      File.WriteAllText(file, made);
      Console.WriteLine(made);
      return 0;
    }
    if (args[0] != "serve" || Array.IndexOf(args, "--usb") < 0 || Option(args, "--dial") != "169.254.60.1") {
      Console.Error.WriteLine("unexpected arguments: " + string.Join(" ", args));
      return 1;
    }
    if (!Directory.Exists(Option(args, "--tensorrt-libs"))) {
      Console.Error.WriteLine("no folder for TensorRT");
      return 1;
    }
    password = File.ReadAllText(auth);
    var stop = new ManualResetEvent(false);
    Console.CancelKeyPress += (s, e) => {
      e.Cancel = true;
      if (mode != "deaf") stop.Set();
    };
    var listener = new TcpListener(IPAddress.Loopback, int.Parse(Option(args, "--status-port")));
    listener.Start();
    new Thread(() => {
      while (true) {
        TcpClient client = listener.AcceptTcpClient();
        new Thread(() => {
          try { Answer(client); } catch (IOException e) { Console.Error.WriteLine("client gone: " + e.Message); } finally { client.Close(); }
        }) { IsBackground = true }.Start();
      }
    }) { IsBackground = true }.Start();
    Console.Error.WriteLine("jetlink-server is serving");
    if (stop.WaitOne(mode == "tour" ? 60000 : Timeout.Infinite)) {
      Console.Error.WriteLine("fake: clean stop");
      return 0;
    }
    Console.Error.WriteLine("fake: crash");
    return 3;
  }

  static string Option(string[] args, string name) {
    int at = Array.IndexOf(args, name);
    return at < 0 ? null : args[at + 1];
  }

  static void Answer(TcpClient client) {
    Stream stream = client.GetStream();
    var reader = new StreamReader(stream);
    string first = reader.ReadLine() ?? "", headers = "", line;
    while (!string.IsNullOrEmpty(line = reader.ReadLine())) headers += line + "\n";
    if (first.StartsWith("POST /api/login ")) {
      bool right = Posted(reader, headers) == "{\"password\":\"" + password + "\"}";
      Send(stream, right ? "200 OK" : "401 Unauthorized", right ? "Set-Cookie: " + cookie + "; Path=/; HttpOnly\r\n" : "", "{}");
    } else if (first.StartsWith("POST /api/command ")) {
      string command = Posted(reader, headers) ?? "";
      const string prepare = "{\"cmd\":\"prepare\",\"sha256\":\"";
      bool signedIn = headers.Contains("Cookie: " + cookie + "\n"), list = command == "{\"cmd\":\"catalog\"}";
      if (signedIn && command.StartsWith(prepare) && mode == "nomodel") {
        Send(stream, "409 Conflict", "", "{\"ok\":false,\"error\":\"it is not in the model index\"}");
      } else if (signedIn && (list || command.StartsWith(prepare))) {
        Console.Error.WriteLine(list ? "fake: asked for the list" : "fake: asked for a model");
        if (list) catalogs++;
        else {
          preparedAt = DateTime.UtcNow;
          prepared = command.Substring(prepare.Length, 64);
        }
        Send(stream, "200 OK", "", "{}");
      } else {
        Console.Error.WriteLine("fake: refused a command");
        Send(stream, "403 Forbidden", "", "{}");
      }
    } else if (first.StartsWith("GET /events ")) {
      if (headers.Contains("Cookie: " + cookie + "\n")) Events(stream); else Send(stream, "401 Unauthorized", "", "{}");
    } else {
      Send(stream, "200 OK", "", "This is the fake server. The real one shows its status page here.");
    }
  }

  /// The body of a POST with the headers the real server wants, else null.
  static string Posted(StreamReader reader, string headers) {
    int length = 0;
    foreach (string h in headers.Split('\n')) if (h.StartsWith("Content-Length: ")) length = int.Parse(h.Substring(16));
    var body = new char[length];
    reader.ReadBlock(body, 0, length);
    return headers.Contains("X-Jetlink: 1\n") && headers.Contains("Content-Type: application/json\n") ? new string(body) : null;
  }

  static void Send(Stream stream, string status, string headers, string body) {
    Write(stream, "HTTP/1.1 " + status + "\r\n" + headers + "Content-Length: " + body.Length + "\r\nConnection: close\r\n\r\n" + body);
  }

  static void Write(Stream stream, string text) {
    byte[] bytes = Encoding.UTF8.GetBytes(text);
    stream.Write(bytes, 0, bytes.Length);
  }

  static void Event(Stream stream, string name, string fields, double age = 0) {
    double t = (DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalSeconds - age;
    Write(stream, "data: {\"event\":\"" + name + "\"," + fields + ",\"t\":" + t.ToString("0.000", CultureInfo.InvariantCulture) + "}\n\n");
  }

  static void Stats(Stream stream, string ms, int slow, double age = 0) {
    Event(stream, "stats", "\"fps\":20,\"slow\":" + slow + ",\"served_ms\":{\"mean\":" + ms + ",\"p99\":" + ms + ",\"max\":" + ms + "}", age);
  }

  static void Events(Stream stream) {
    Write(stream, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\nretry: 2000\n\n");
    Event(stream, "server", "\"state\":\"serving\"");
    Event(stream, "inventory", "\"models\":[{\"sha256\":\"abcdef0123456789\",\"name\":\"Fake Model\"}]");
    Stats(stream, "17.4", 0, 60);
    string before = "";
    int listed = 0;
    while (mode == "first" || mode == "nomodel" || mode == "broken") {
      if (listed != catalogs) {
        listed = catalogs;
        Event(stream, "catalog", mode == "nomodel" ? "\"error\":\"no network\",\"models\":[]" : "\"error\":null,\"models\":[]");
      }
      double p = prepared == null ? -1 : (DateTime.UtcNow - preparedAt).TotalSeconds;
      string model = "\"sha256\":\"" + prepared + "\"";
      if (p >= 0 && p < 3) Event(stream, "download", model + ",\"state\":\"progress\",\"bytes\":300000000,\"total\":764143646");
      if (p >= 3 && mode == "broken") Event(stream, "download", model + ",\"state\":\"failed\",\"detail\":\"the line is dead\"");
      else if (p >= 3 && p < 6) Event(stream, "engine", model + ",\"state\":\"building\",\"frac\":0.5");
      else if (p >= 6) {
        Event(stream, "engine", model + ",\"state\":\"ready\"");
        Event(stream, "link", "\"state\":\"waiting\"");
      }
      Thread.Sleep(1000);
      if (p < 0) Write(stream, ": keepalive\n\n");
    }
    while (true) {
      double s = (DateTime.UtcNow - started).TotalSeconds;
      bool tour = mode == "tour";
      string link = (tour ? s >= 8 && s < 50 : mode != "unplug" || s < 3) ? "connected" : "waiting";
      string engine = tour && s >= 8 && s < 18 ? "building" : "ready";
      string sha = mode != "models" || s < 8 ? "abcdef0123456789" : s < 16 ? "1111111111111111" : "2222222222222222";
      if (listed != catalogs) {
        listed = catalogs;
        Event(stream, "catalog", mode != "models" && !tour ? "\"error\":\"no network\",\"models\":[]" : "\"error\":null,\"models\":["
          + "{\"sha256\":\"1111111111111111\",\"name\":\"Other Model v1.3 (December 17, 2026)\"},"
          + "{\"sha256\":\"abcdef0123456789\",\"name\":\"Fake Model v1.1 (November 20, 2026)\"}]");
      }
      if (link + engine + sha != before || engine == "building") {
        Event(stream, "link", "\"state\":\"" + link + "\",\"medium\":\"" + (mode == "network" ? "tcp" : "usb3") + "\"");
        Event(stream, "engine", "\"state\":\"" + engine + "\",\"sha256\":\"" + sha + "\",\"frac\":" + ((s - 8) / 10).ToString("0.00", CultureInfo.InvariantCulture));
      }
      before = link + engine + sha;
      if (mode == "serve" || mode == "network" || mode == "models" || mode == "deaf" || mode == "unplug" && s < 3 || mode == "freeze" && s < 2 || tour && s >= 18 && s < 36) Stats(stream, "17.4", 0);
      if (tour && s >= 36 && s < 43) Stats(stream, "71.0", 9);
      Thread.Sleep(1000);
    }
  }
}
