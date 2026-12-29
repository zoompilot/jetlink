// Tests.exe <folder with JetlinkTray.exe and the fake jetlink-server.exe>
// The state logic, then the real processes. Ends with 1 if anything failed.
// Tests.exe <folder> real: only the app with the real server, no comma plugged in.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Windows.Forms;

static class Tests {
  static int passed, failed;
  static string fake, folder;
  static readonly List<string> balloons = new List<string>();

  [DllImport("user32.dll", SetLastError = true)] static extern bool PostThreadMessage(int thread, uint message, IntPtr w, IntPtr l);

  [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr window, int message, IntPtr w, IntPtr l);

  static int Main(string[] args) {
    fake = Path.Combine(Path.GetFullPath(args[0]), "jetlink-server.exe");
    folder = Path.Combine(Path.GetTempPath(), "jetlink tray tests " + Guid.NewGuid().ToString("N"));
    Directory.CreateDirectory(folder);
    Log.File = Path.Combine(folder, "tests.log");
    UsedBefore(folder);
    try {
      foreach (Action test in args.Length == 2 && args[1] == "real" ? new Action[] { RealServer } : new Action[] { Colours, StaleData, BadEvents, Delays, LogLimit, CopyPassword, Names, NeedsModel, Computer, Download, DownloadFails, CopyOld, Window, DriverOffer, DriverFiles, ServeCrashStop, ModelChanges, Freeze, Unplug, Network, Deaf, WrongPassword, FirstStart, FirstStartFails, CannotStart, App, AskedToQuit }) {
        Console.WriteLine(test.Method.Name);
        test();
      }
    } catch (Exception e) {
      Check("no exception: " + e, false);
    }
    if (failed > 0) Console.WriteLine(File.ReadAllText(Log.File));
    Console.WriteLine(passed + " passed, " + failed + " failed");
    return failed == 0 ? 0 : 1;
  }

  static void Check(string what, bool ok) {
    if (ok) passed++; else failed++;
    Console.WriteLine((ok ? "  ok    " : "  FAIL  ") + what);
  }

  // The state logic, with a clock of its own: now 100, unix time 5000.

  static Status Fed(params string[] events) {
    var status = new Status(0) { Open = true, LastContact = 100 };
    foreach (string e in events) status.Apply(e.Replace('\'', '"'), 100, 5000);
    return status;
  }
  const string Connected = "{'event':'link','state':'connected'}", Ready = "{'event':'engine','state':'ready','sha256':'aa11'}";
  static string Stats(string fps, string slow, string p99, int t = 5000) {
    return "{'event':'stats','t':" + t + ",'fps':" + fps + ",'slow':" + slow + ",'served_ms':{'mean':17.4,'p99':" + p99 + "}}";
  }
  static void Shows(string what, Light light, string text, Status status, double now = 100) {
    State state = status.Judge(now);
    Check(what + " -> " + state.Light + ", " + state.Line, state.Light == light && state.Line.Contains(text));
  }

  static void Colours() {
    Shows("process up, no answer yet", Light.Yellow, "Starting", new Status(90));
    Shows("no answer for a minute", Light.Red, "does not answer", new Status(30));
    Shows("stream open, nothing said", Light.Yellow, "unknown", Fed());
    Shows("waiting", Light.Yellow, "Waiting for the comma", Fed("{'event':'link','state':'waiting'}", Ready));
    Shows("no driver", Light.Red, "cannot be opened. Windows has no driver", Fed("{'event':'link','state':'waiting','detail':'could not open the gadget: Windows has no driver'}", Ready));
    Shows("nothing plugged in", Light.Yellow, "Waiting for the comma", Fed("{'event':'link','state':'waiting','detail':'waiting for a jetlink gadget at 1209:0001'}", Ready));
    Shows("unplugged", Light.Yellow, "Waiting for the comma", Fed("{'event':'link','state':'disconnected'}", Ready));
    Shows("waiting, no frames count", Light.Yellow, "Waiting", Fed("{'event':'link','state':'waiting'}", Ready, Stats("20", "0", "18")));
    Shows("preparing", Light.Yellow, "42%", Fed(Connected, "{'event':'engine','state':'building','sha256':'aa11','frac':0.42}"));
    Shows("loading, no progress given", Light.Yellow, "progress unknown", Fed(Connected, "{'event':'engine','state':'loading'}"));
    Shows("model failed", Light.Red, "out of memory", Fed(Connected, "{'event':'engine','state':'failed','detail':'out of memory'}"));
    Shows("server stopping", Light.Yellow, "Stopping", Fed(Connected, Ready, Stats("20", "0", "18"), "{'event':'server','state':'stopping'}"));
    Shows("connected, parked", Light.Yellow, "no frames", Fed(Connected, Ready));
    Shows("frames on time", Light.Green, "Big Model, 17.4 ms a frame, 19.9 fps",
      Fed(Connected, Ready, "{'event':'inventory','models':[{'sha256':'aa11','name':'Big Model'}]}", Stats("19.9", "0", "18.6")));
    Shows("no name given", Light.Green, "Model aa11", Fed(Connected, Ready, Stats("20", "0", "50")));
    Shows("over the budget", Light.Red, "Slow frames", Fed(Connected, Ready, Stats("20", "0", "50.1")));
    Shows("one slow frame", Light.Red, "Slow frames", Fed(Connected, Ready, Stats("20", "1", "18")));
    Shows("missing frames", Light.Yellow, "some frames missing", Fed(Connected, Ready, Stats("12", "0", "18")));
    Shows("no frame time", Light.Yellow, "unknown", Fed(Connected, Ready, Stats("20", "0", "null")));
    Shows("no slow count", Light.Yellow, "unknown", Fed(Connected, Ready, Stats("20", "null", "18")));
    Shows("no frame rate", Light.Yellow, "unknown fps", Fed(Connected, Ready, Stats("null", "0", "18")));
    const string network = "{'event':'link','state':'connected','peer':'169.254.60.1:5599','medium':'tcp'}";
    Shows("network cable, parked", Light.Yellow, "Comma connected over network cable, no frames now", Fed(network, Ready));
    Shows("network cable, slow", Light.Red, "Slow frames over network cable", Fed(network, Ready, Stats("20", "1", "18")));
    Shows("network cable, after no USB driver", Light.Green, "Serving over network cable, frames on time",
      Fed("{'event':'link','state':'waiting','detail':'could not open the gadget: Windows has no driver'}", network, Ready, Stats("20", "0", "18")));
    Shows("USB names no cable", Light.Green, "Serving, frames on time", Fed("{'event':'link','state':'connected','peer':'usb','medium':'usb3'}", Ready, Stats("20", "0", "18")));
    string tooltip = Fed(network, Ready, Stats("20", "0", "18")).Judge(100).Tooltip;
    Check("in the tooltip: " + tooltip, tooltip.StartsWith("Jetlink: Serving over network cable, frames on time") && tooltip.Length <= 63);
    Status refused = Fed(Connected, Ready, Stats("20", "0", "18"));
    refused.Refused = true;
    Shows("sign-in refused", Light.Red, "Status unknown", refused);
    Check("the tooltip fits", new State(Light.Red, string.Concat(Enumerable.Repeat("word ", 40))).Tooltip.Length <= 63);
    Check("one long word too", new State(Light.Red, new string('x', 200)).Tooltip.Length <= 63);
  }

  static void Names() {
    const string list = "{'event':'catalog','error':null,'models':[{'sha256':'aa22','name':'Other'},"
      + "{'sha256':'aa11','name':'Fairy Tale Model v1.1 (November 20, 2026)'},{'sha256':'aa11','name':'Its twin'}]}";
    const string inventory = "{'event':'inventory','loaded':'aa22','models':[{'sha256':'aa11','name':'Old name'}]}";
    Status status = Fed(Connected, Ready, inventory, list, Stats("19.9", "0", "18.6"));
    Shows("listed", Light.Green, "on time. Fairy Tale Model v1.1 (November 20, 2026), 17.4 ms a frame", status);
    Check("in the menu", status.Loaded(100) == "Fairy Tale Model v1.1 (November 20, 2026)" && status.Unlisted == null);
    string tooltip = status.Judge(100).Tooltip;
    Check("short in the tooltip: " + tooltip, tooltip == "Jetlink: Serving, frames on time. Fairy Tale Model v1.1...");
    tooltip = Fed("{'event':'link','state':'waiting'}", Ready, list).Judge(100).Tooltip;
    Check("and with no date: " + tooltip, tooltip == "Jetlink: Waiting for the comma. Fairy Tale Model v1.1");
    status.Apply("{\"event\":\"catalog\",\"error\":\"no network\",\"models\":[]}", 100, 5000);
    Shows("a failed list changes nothing", Light.Green, "Fairy Tale Model v1.1 (", status);
    Check("and is kept for the log", status.CatalogError == "no network");
    status.Apply("{\"event\":\"engine\",\"state\":\"ready\",\"sha256\":\"aa1122334455\"}", 100, 5000);
    Shows("not in the list", Light.Green, "on time. Model aa112233, ", status);
    Check("so ask for it", status.Loaded(100) == "Model aa112233" && status.Unlisted == "aa1122334455");
    status.Apply("{\"event\":\"engine\",\"state\":\"building\",\"sha256\":\"aa22\"}", 100, 5000);
    Check("one in preparation is not loaded", status.Loaded(100) == null && status.Unlisted == null);
    status = Fed(Connected, Ready, list);
    status.Open = false;
    Check("not known from a silent server", status.Loaded(102) != null && status.Loaded(104) == null);
  }

  static void StaleData() {
    Status status = Fed(Connected, Ready, Stats("20", "0", "18"));
    Shows("just now", Light.Green, "on time", status, 102.9);
    Shows("3 s later, stream still open", Light.Yellow, "no frames", status, 103.1);
    status.Open = false;
    Shows("stream lost 2 s ago", Light.Green, "on time", status, 102);
    Shows("stream lost 4 s ago", Light.Yellow, "Status unknown", status, 104);
    Shows("stream lost 11 s ago", Light.Red, "Status unknown", status, 111);
    Shows("history replayed", Light.Yellow, "no frames", Fed(Connected, Ready, Stats("20", "0", "18", 4940)));
    Shows("2 s old on arrival, now 1.5 s later", Light.Yellow, "no frames", Fed(Connected, Ready, Stats("20", "0", "18", 4998)), 101.5);
    Shows("no time in the report", Light.Yellow, "no frames", Fed(Connected, Ready, "{'event':'stats','fps':20,'slow':0,'served_ms':{'mean':17,'p99':18}}"));
  }

  static void BadEvents() {
    foreach (string bad in new[] { "[]", "7", "{'event':" }) {
      bool threw = false;
      try { Fed(bad); } catch (ArgumentException) { threw = true; } catch (InvalidOperationException) { threw = true; }
      Check("refuses " + bad, threw);
    }
    Shows("odd types", Light.Yellow, "unknown", Fed("{'event':'inventory','models':[3,null,{}]}", "{'event':'link','state':5}", "{'event':'new'}", "{}"));
  }

  static void Delays() {
    Check("1 2 4 8 16 32 60 60", string.Join(" ", Enumerable.Range(1, 8).Select(Supervisor.RestartDelay)) == "1 2 4 8 16 32 60 60");
    Check("no overflow", Supervisor.RestartDelay(5000) == 60);
  }

  static void LogLimit() {
    string normal = Log.File;
    int limit = Log.Limit;
    string old = Path.Combine(folder, "small.old.log");
    Func<string, long> size = path => new FileInfo(path).Length;
    Check("1 MB together", 2 * limit == 1 << 20);
    Log.File = Path.Combine(folder, "small.log");
    Log.Limit = 1000;
    long most = 0;
    for (int i = 0; i < 200; i++) {
      Log.Write("line " + i);
      most = Math.Max(most, size(Log.File));
    }
    Check("two files, never over the limit", most <= 1000 && size(old) <= 1000 && size(old) > 900);
    Check("the last line is there", File.ReadAllText(Log.File).Contains("line 199"));
    Log.Limit = limit;
    // What an older version left.
    File.WriteAllText(old, new string('o', 5 << 20));
    File.WriteAllText(Log.File, "short\r\n");
    Log.Write("after the update");
    Check("a big old file goes at once", !File.Exists(old) && Count("short") == 1 && Count("after the update") == 1);
    File.WriteAllText(old, new string('o', 5 << 20));
    File.WriteAllText(Log.File, new string('x', 5 << 20) + "the end\r\n");
    Log.Write("after the update");
    Check("of a big log the last part stays", size(old) == limit && File.ReadAllText(old).EndsWith("xthe end\r\n") && size(Log.File) < 100);
    Log.Write(new string('\u20ac', 5 << 20));
    Check("one huge line is cut, and says so", size(Log.File) < 31000 && Count("... (5242880 characters)") == 1);
    for (int i = 0; i < 100; i++) Log.Write(new string('\u20ac', 20000));
    Check("many of them stay within 1 MB", size(Log.File) <= limit && size(old) <= limit && size(old) > limit - 31000);
    Log.File = folder;
    Log.Write("cannot be written");
    Check("says it cannot write", Log.Problem != null);
    Log.File = normal;
    Log.Write("back");
    Check("and that it can again", Log.Problem == null);
  }

  /// The dialog with a clipboard of its own, on a thread like the app's.
  static void CopyPassword() {
    Exception error = null;
    var thread = new Thread(() => {
      try {
        DataObject got = null;
        bool locked = true;
        using (var dialog = new PasswordDialog("fake-secret", data => { if (locked) throw new ExternalException("locked"); got = data; })) {
          dialog.Show();
          Check("says nothing before", dialog.Said.Text == "");
          dialog.AcceptButton.PerformClick();
          Check("a locked clipboard is said", dialog.Said.Text.StartsWith("Could not copy") && dialog.Said.Text.Contains("by hand"));
          Check("and logged without the password", Count("not copied: locked") == 1 && Count("fake-secret") == 0);
          locked = false;
          dialog.AcceptButton.PerformClick();
          Check("copied, and said", got != null && got.GetText() == "fake-secret" && dialog.Said.Text == "Copied");
          Check("not for the clipboard's history or cloud", new[] { "ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory", "CanUploadToCloudClipboard" }
            .All(name => got.GetDataPresent(name) && ((MemoryStream)got.GetData(name)).ToArray().SequenceEqual(new byte[4])));
          dialog.CancelButton.PerformClick();
          Check("Close closes it", dialog.IsDisposed);
        }
      } catch (Exception e) { error = e; }
    });
    thread.SetApartmentState(ApartmentState.STA);
    thread.Start();
    thread.Join();
    Check("no exception " + error, error == null);
  }

  // The setup, with a wheel of small files on localhost.

  /// A folder of data that has had a model, not the default one.
  static void UsedBefore(string data) {
    Directory.CreateDirectory(data);
    File.WriteAllText(Path.Combine(data, "last-loaded.json"), "{\"sha256\":\"" + new string('1', 64) + "\",\"frame_skip\":4}");
  }

  static string NewFolder(string name) { return Directory.CreateDirectory(Path.Combine(folder, name)).FullName; }

  /// Serves `Data` in ranges, as pypi.nvidia.com does.
  sealed class WheelServer {
    public byte[] Data;
    /// Closes each connection after so many bytes; how many bytes went out; the first byte of each request.
    public volatile int BreakAfter = int.MaxValue;
    public volatile bool NoRanges, Silent;
    public long Sent;
    public readonly List<long> Asked = new List<long>();
    public readonly string Url;

    public WheelServer() {
      var listener = new TcpListener(IPAddress.Loopback, 0);
      listener.Start();
      Url = "http://127.0.0.1:" + ((IPEndPoint)listener.LocalEndpoint).Port + "/x.whl";
      new Thread(() => {
        while (true) {
          TcpClient client = listener.AcceptTcpClient();
          new Thread(() => {
            try { Answer(client); } catch (IOException) { Console.WriteLine("  (the client closed the download)"); } finally { client.Close(); }
          }) { IsBackground = true }.Start();
        }
      }) { IsBackground = true }.Start();
    }

    void Answer(TcpClient client) {
      Stream stream = client.GetStream();
      var reader = new StreamReader(stream);
      string line;
      long from = 0, to = Data.Length - 1;
      while (!string.IsNullOrEmpty(line = reader.ReadLine()))
        if (line.StartsWith("Range: bytes=")) {
          string[] ends = line.Substring(13).Split('-');
          from = long.Parse(ends[0]);
          to = long.Parse(ends[1]);
        }
      lock (Asked) Asked.Add(from);
      if (NoRanges) from = 0;
      byte[] head = Encoding.ASCII.GetBytes((NoRanges ? "HTTP/1.1 200 OK\r\n" : "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes " + from + "-" + to + "/" + Data.Length + "\r\n")
        + "Content-Length: " + (to - from + 1) + "\r\nConnection: close\r\n\r\n");
      stream.Write(head, 0, head.Length);
      int n = (int)Math.Min(BreakAfter, to - from + 1);
      if (Silent) n = 1000;
      stream.Write(Data, (int)from, n);
      Interlocked.Add(ref Sent, n);
      if (Silent) Thread.Sleep(20000);
    }
  }

  static readonly byte[][] contents = new[] { 2000000, 100, 700000, 600000 }.Select((size, seed) => {
    var bytes = new byte[size];
    new Random(seed).NextBytes(bytes);
    return bytes;
  }).ToArray();

  static string Sha(byte[] bytes) { using (SHA256 hash = SHA256.Create()) return string.Concat(hash.ComputeHash(bytes).Select(b => b.ToString("x2"))); }

  /// Two files for every GPU, and one each for two generations.
  static Setup WheelSetup(string data, WheelServer server) {
    var wheel = new MemoryStream();
    var files = new List<WheelFile>();
    foreach (byte[] content in contents) {
      wheel.Write(new byte[77], 0, 77);
      long offset = wheel.Position;
      using (var deflate = new DeflateStream(wheel, CompressionMode.Compress, true)) deflate.Write(content, 0, content.Length);
      files.Add(new WheelFile("file" + files.Count + ".dll", offset, wheel.Position - offset, content.Length, Sha(content)));
    }
    if (server.Data == null) server.Data = wheel.ToArray();
    return new Setup(data, Path.Combine(data, "none")) {
      Wheel = server.Url, Common = files.Take(2).ToArray(), Generations = new Dictionary<string, WheelFile> { { "8.6", files[2] }, { "12.0", files[3] } },
      NvidiaSmi = Smi("591.74, 8.6, NVIDIA GeForce RTX 3080"), FreeBytes = () => 100000000000, WindowsBuild = () => 26100, RetrySeconds = 0.05,
    };
  }

  /// A stand-in for nvidia-smi.exe.
  static string Smi(string says, int code = 0) {
    string path = Path.Combine(folder, "smi " + Guid.NewGuid().ToString("N") + ".cmd");
    File.WriteAllText(path, "@echo " + says + "\r\n@exit /b " + code + "\r\n");
    return path;
  }

  static bool Finished(Setup setup) {
    setup.Problem = null;
    // As the supervisor does: it waits for a run that still ends.
    return Until(() => { if (!setup.Ready && setup.Problem == null) setup.Begin(); return setup.Ready || setup.Problem != null; }, 30);
  }

  static void Fails(string what, string text, Setup setup) {
    Check(what + ": " + (Finished(setup) ? setup.Problem : "still runs"), !setup.Ready && setup.Problem != null && setup.Problem.Contains(text));
  }

  static bool Arrived(Setup setup, params int[] which) {
    return Directory.GetFiles(setup.Libraries).Select(Path.GetFileName).OrderBy(n => n).SequenceEqual(which.Select(i => "file" + i + ".dll"))
      && which.All(i => File.ReadAllBytes(Path.Combine(setup.Libraries, "file" + i + ".dll")).SequenceEqual(contents[i]));
  }

  static void NeedsModel() {
    string data = NewFolder("needs"), last = Path.Combine(data, "last-loaded.json"), pick = Path.Combine(data, "pick.json");
    var setup = new Setup(data, data);
    string ours = "{\"sha256\":\"" + Setup.ModelSha256 + "\"}", other = "{\"sha256\":\"" + new string('2', 64) + "\"}";
    Check("a new folder", setup.NeedsModel());
    File.WriteAllText(pick, ours);
    Check("asked for, never loaded", setup.NeedsModel());
    File.WriteAllText(pick, "{\"ref\":\"" + Setup.ModelRef + "\"}");
    Check("the same by its ref", setup.NeedsModel());
    File.WriteAllText(pick, "{\"ref\":\"" + new string('3', 40) + "\"}");
    Check("not when the comma picked another", !setup.NeedsModel());
    File.WriteAllText(pick, other);
    Check("not when another was picked", !setup.NeedsModel());
    File.WriteAllText(pick, "{broken");
    Check("a broken file is no pick", setup.NeedsModel());
    File.Delete(pick);
    File.WriteAllText(last, other);
    Check("not when another was loaded", !setup.NeedsModel());
    File.WriteAllText(last, ours);
    Check("loaded once, but its files are gone", setup.NeedsModel());
    Directory.CreateDirectory(Path.Combine(data, "engines"));
    File.WriteAllText(Path.Combine(data, "engines", Setup.ModelSha256.Substring(0, 16) + ".trt.plan"), "");
    Check("not when it is here", !setup.NeedsModel());
  }

  static void Computer() {
    var server = new WheelServer();
    string data = NewFolder("computer");
    Setup setup = WheelSetup(data, server);
    setup.WindowsBuild = () => 19045;
    Fails("Windows 10", "Windows 11", setup);
    setup.WindowsBuild = () => 26100;
    setup.NvidiaSmi = Path.Combine(folder, "none.exe");
    Fails("no driver", "No NVIDIA driver", setup);
    setup.NvidiaSmi = Smi("572.83, 8.6, NVIDIA GeForce RTX 3080");
    Fails("old driver", "572.83. Jetlink needs version 580", setup);
    setup.NvidiaSmi = Smi("No devices were found", 6);
    Fails("no GPU", "No devices were found", setup);
    setup.NvidiaSmi = Smi("591.74, 13.0, NVIDIA GeForce RTX 6090");
    Fails("unknown GPU", "does not know this graphics card: NVIDIA GeForce RTX 6090, compute capability 13.0", setup);
    setup.NvidiaSmi = Smi("Hello");
    Fails("unknown answer", "Hello", setup);
    setup.NvidiaSmi = Smi("580.00, 8.6, NVIDIA GeForce RTX 3080");
    setup.FreeBytes = () => 4900000000;
    Fails("disk almost full", "needs 5 GB on ", setup);
    Check("nothing was downloaded", server.Asked.Count == 0 && !Directory.Exists(setup.Libraries));
    Check("the real Windows and disk can be asked", new Setup(data, data).WindowsBuild() > 10000 && new Setup(data, data).FreeBytes() > 0);
    foreach (WheelFile file in new Setup(data, data).Common.Concat(new Setup(data, data).Generations.Values)) Check(file.Name + " has a sha256 and a place", file.Sha256.Length == 64 && file.Offset + file.Packed < 1954879825);
  }

  static void Download() {
    var server = new WheelServer();
    string data = NewFolder("download");
    Setup setup = WheelSetup(data, server);
    Check("three files, only this GPU's: " + setup.Problem, Finished(setup) && setup.Ready && Arrived(setup, 0, 1, 2));
    Check("one request each", server.Asked.Count == 3);
    setup = WheelSetup(data, server);
    setup.Wheel = "http://127.0.0.1:" + FreePort() + "/";
    Check("a second start uses no network", Finished(setup) && setup.Ready && !setup.Working && server.Asked.Count == 3);
    setup.Ready = false;
    setup.NvidiaSmi = Path.Combine(folder, "none.exe");
    Check("and goes on when the GPU does not answer", Finished(setup) && setup.Ready && Count("going on with the TensorRT files") == 1);
    setup = WheelSetup(data, server);
    setup.NvidiaSmi = Smi("591.74, 12.0, NVIDIA GeForce RTX 5080");
    Check("another GPU gets its file", Finished(setup) && setup.Ready && Arrived(setup, 0, 1, 2, 3) && server.Asked.Count == 4);

    server = new WheelServer { BreakAfter = 300000 };
    setup = WheelSetup(NewFolder("breaks"), server);
    Check("goes on after each break: " + setup.Problem, Finished(setup) && setup.Ready && Arrived(setup, 0, 1, 2));
    Check("no byte twice, " + server.Asked.Count + " requests", server.Asked.Count > 8 && server.Sent == setup.Common.Sum(f => f.Packed) + setup.Generations["8.6"].Packed);
  }

  static void DownloadFails() {
    var server = new WheelServer { BreakAfter = 0 };
    Setup setup = WheelSetup(NewFolder("no network"), server);
    string url = setup.Wheel;
    setup.Wheel = "http://127.0.0.1:" + FreePort() + "/";
    Fails("no network", "Check the internet connection", setup);
    setup.Wheel = url;
    Fails("a dead line", "The connection was closed", setup);
    server.BreakAfter = int.MaxValue;
    server.Silent = true;
    setup.Problem = null;
    setup.Begin();
    string packed = Path.Combine(setup.Libraries, "file0.dll.packed.part");
    Check("shows how far", Until(() => setup.Progress > 0, 10) && setup.Step.Contains("NVIDIA") && setup.Detail.EndsWith(" MB"));
    setup.Cancel();
    Check("cancel ends it at once", Until(() => !setup.Working, 3) && setup.Problem == null && !setup.Ready);
    Check("and keeps what came", new FileInfo(packed).Length == 1000);
    server.Silent = false;
    lock (server.Asked) server.Asked.Clear();
    Check("the next try goes on there", Finished(setup) && setup.Ready && Arrived(setup, 0, 1, 2) && server.Asked[0] == setup.Common[0].Offset + 1000);

    server = new WheelServer();
    setup = WheelSetup(NewFolder("wrong"), server);
    byte[] right = server.Data;
    server.Data = right.ToArray();
    server.Data[setup.Common[0].Offset + 1000] ^= 1;
    Fails("a changed byte", "is not the file that Jetlink expects", setup);
    Check("deleted", Directory.GetFiles(setup.Libraries).Length == 0);
    server.Data = Enumerable.Repeat((byte)255, right.Length).ToArray();
    Fails("no zip data", "is not the file that Jetlink expects", setup);
    server.NoRanges = true;
    Fails("no ranges", "did not send the part", setup);
    Check("nothing kept of them", Directory.GetFiles(setup.Libraries).Length == 0);
    server.NoRanges = false;
    server.Data = right;
    // A folder with the file's name: Windows refuses to write it.
    Directory.CreateDirectory(Path.Combine(setup.Libraries, "file1.dll.packed.part"));
    Fails("no permission to write", "denied", setup);
    Directory.Delete(Path.Combine(setup.Libraries, "file1.dll.packed.part"));
    Check("and then it works", Finished(setup) && setup.Ready && Arrived(setup, 0, 1, 2));
  }

  static void CopyOld() {
    string old = NewFolder("old"), from = Path.Combine(old, "data", "jetlink"), data = NewFolder("new data");
    Directory.CreateDirectory(Path.Combine(from, "models"));
    Directory.CreateDirectory(Path.Combine(from, "engines", "tmp1"));
    foreach (string name in new[] { "models\\a.onnx", "engines\\a.plan", "engines\\a.json", "engines\\b.plan.part", "web-auth.json", "web-password.bin", "tray.log" }) File.WriteAllText(Path.Combine(from, name), name);
    UsedBefore(from);
    File.WriteAllText(Path.Combine(from, "pick.json"), "{}");
    File.WriteAllText(Path.Combine(data, "pick.json"), "{\"sha256\":\"" + Setup.ModelSha256 + "\"}");
    Func<string, string[]> list = d => Directory.GetFiles(d, "*", SearchOption.AllDirectories).Select(f => f.Substring(d.Length + 1)).OrderBy(f => f, StringComparer.Ordinal).ToArray();
    string[] before = list(from);
    Check("finds the data", Setup.OldData(old, data) == from && Setup.OldData(from, data) == from);
    Check("not in its own folder", Setup.OldData(from, from) == null);
    Check("nor in any other", Setup.OldData(NewFolder("empty"), data) == null);
    var setup = new Setup(data, data);
    setup.CopyFrom(from);
    setup.FreeBytes = () => 3;
    Fails("no room", "not enough free disk space", setup);
    Check("nothing half done", list(data).SequenceEqual(new[] { "pick.json" }) && setup.NeedsModel());
    setup.FreeBytes = () => 1000000;
    Check("copied: " + setup.Problem, Finished(setup) && setup.Ready && !setup.NeedsModel());
    Check("only the models: " + string.Join(" ", list(data)), list(data).SequenceEqual(new[] { "engines\\a.json", "engines\\a.plan", "last-loaded.json", "models\\a.onnx", "pick.json" }));
    Check("whole", File.ReadAllText(Path.Combine(data, "models", "a.onnx")) == "models\\a.onnx" && File.ReadAllText(Path.Combine(data, "pick.json")) == "{}");
    Check("the old folder is as it was", list(from).SequenceEqual(before));
  }

  static void Window() {
    Exception error = null;
    var thread = new Thread(() => {
      try {
        string did = "";
        using (var window = new SetupWindow(() => did += "cancel ", () => did += "again ", () => did += "copy")) {
          window.Show();
          window.Tell(new State(Light.Yellow, "Downloading", "1 of 2 MB"), 0.5);
          Check("shows the step", window.Said.Text == "Downloading" && window.How.Text == "1 of 2 MB");
          window.Main.PerformClick();
          window.Tell(new State(Light.Yellow, "Asking"), double.NaN);
          window.Tell(new State(Light.Red, "Setup stopped", "why"), double.NaN);
          Check("and a failure", window.How.Text == "why" && window.Main.Text == "Try again");
          window.Main.PerformClick();
          window.Old.PerformClick();
          Check("the buttons work: " + did, did == "cancel again copy");
        }
        using (var window = new SetupWindow(null, null, null)) {
          window.Show();
          Check("no copy when there is a model", !window.Old.Visible);
        }
      } catch (Exception e) { error = e; }
    });
    thread.SetApartmentState(ApartmentState.STA);
    thread.Start();
    thread.Join();
    Check("no exception " + error, error == null);
  }

  // The USB driver, with answers of our own instead of Windows'.

  static volatile int usb;                    // what a look finds
  static volatile int looks, prompts;
  static volatile Func<int> approve;          // what the elevated program answers

  static UsbDriver NewDriver(int found, bool offers = true) {
    usb = found;
    looks = prompts = 0;
    approve = () => usb = UsbDriver.Ready;
    return new UsbDriver("no such file.exe", offers) {
      Patience = 0.4, Again = 0.1,
      Look = () => { looks++; return usb; },
      Install = () => { prompts++; return approve(); },
    };
  }
  static bool Sees(UsbDriver driver, Func<bool> done, double seconds = 5) {
    return Until(() => { driver.Tick(); Application.DoEvents(); return done(); }, seconds);
  }
  static bool Says(UsbDriver driver, string said) { return Sees(driver, () => driver.Window != null && driver.Window.Said.Text.Contains(said)); }
  /// Long enough for every look and wait of NewDriver.
  static bool Quiet(UsbDriver driver) { return !Sees(driver, () => driver.Window != null, 1.5) && driver.Idle; }

  static void OnUiThread(Action test) {
    Exception error = null;
    var thread = new Thread(() => { try { test(); } catch (Exception e) { error = e; } });
    thread.SetApartmentState(ApartmentState.STA);
    thread.Start();
    thread.Join();
    Check("no exception " + error, error == null);
  }

  static void DriverOffer() {
    OnUiThread(() => {
      UsbDriver driver = NewDriver(UsbDriver.Ready);
      Check("installed, also by Zadig: no window", Quiet(driver) && looks == 1);
      driver = NewDriver(UsbDriver.NoComma);
      Check("no comma: no window", Quiet(driver) && looks == 1);
      usb = UsbDriver.NoDriver;
      Check("not before a device came", Quiet(driver) && looks == 1);
      driver.Changed();
      Check("a first plug-in offers it", Says(driver, "is not installed") && driver.Window.Main.Text == "Install driver" && driver.Window.How.Text.Contains("tool to get administrator rights, get them now"));
      Check("not above other windows, and no key starts it", !driver.Window.TopMost && driver.Window.AcceptButton == null && driver.Window.ActiveControl == driver.Window.Later);
      Check("and waits for the click", !Sees(driver, () => prompts > 0, 1.5));

      driver.Window.Later.PerformClick();
      Check("Later", driver.Window == null && Quiet(driver) && prompts == 0);
      driver.Changed();
      Check("the next plug-in does not ask again", Quiet(driver));
      driver.Ask();
      Check("the menu item does", Says(driver, "is not installed"));

      approve = () => 1223;
      driver.Window.Main.PerformClick();
      Check("refused", Says(driver, "was not installed") && driver.Window.How.Text.Contains("approval was not given") && driver.Window.Main.Text == "Try again" && driver.Window.Main.Enabled);
      Check("one prompt, and the reason stays", !Sees(driver, () => prompts != 1 || !driver.Window.Said.Text.Contains("was not installed"), 1.5));
      approve = () => UsbDriver.NotAdmin;
      driver.Window.Main.PerformClick();
      Check("approved by an account without the rights", Sees(driver, () => driver.Window.How.Text.Contains("no administrator rights")) && prompts == 2);
      approve = () => 1260;
      driver.Window.Main.PerformClick();
      Check("blocked by a rule", Sees(driver, () => driver.Window.How.Text.Contains("0x4EC") && driver.Window.How.Text.Contains("Do not turn security software off")));
      approve = () => { throw new FileNotFoundException("it is gone"); };
      driver.Window.Main.PerformClick();
      Check("the program was removed", Sees(driver, () => driver.Window.How.Text.Contains("it is gone")) && prompts == 4);
      approve = () => usb = UsbDriver.Ready;
      driver.Window.Main.PerformClick();
      Check("tried again, and it works", Says(driver, "is installed") && prompts == 5 && !driver.Window.Main.Visible && driver.Window.Later.Text == "Close");
      driver.Window.Later.PerformClick();
      driver.Changed();
      Check("and that is all", Quiet(driver));

      driver = NewDriver(UsbDriver.NoDriver);
      Until(() => { driver.Tick(); return looks > 1; }, 5);
      usb = UsbDriver.Ready;
      Check("Windows binds it by itself: no window", Quiet(driver) && looks > 2);

      driver = NewDriver(UsbDriver.NoDriver);
      Check("offered", Says(driver, "is not installed"));
      usb = UsbDriver.NoComma;
      driver.Changed();
      Check("unplugged while the window is open", Says(driver, "not connected") && !driver.Window.Main.Enabled);
      usb = UsbDriver.NoDriver;
      driver.Changed();
      Check("and back", Says(driver, "is not installed") && driver.Window.Main.Enabled && driver.Window.Main.Text == "Install driver");
      approve = () => usb = UsbDriver.NoComma;
      driver.Window.Main.PerformClick();
      Check("unplugged during the prompt", Says(driver, "not connected") && !driver.Window.Main.Enabled);
      usb = UsbDriver.Ready;
      driver.Changed();
      Check("installed in another way", Says(driver, "is installed"));
      driver.Window.Close();

      driver = NewDriver(UsbDriver.NoDriver);
      driver.Quiet = true;
      Check("a comma on the network cable: no window", !Sees(driver, () => driver.Window != null, 1.5));
      driver.Ask();
      Check("the menu item still works", Says(driver, "is not installed"));
      driver.Window.Close();

      driver = NewDriver(UsbDriver.NoDriver, false);
      Check("a silent setup: looks, no window", Quiet(driver) && looks == 1 && prompts == 0);
      driver.Ask();
      Check("but the menu item works", Says(driver, "is not installed"));
      driver.Window.Close();
      driver = NewDriver(UsbDriver.NoComma);
      driver.Ask();
      Check("the menu item with no comma", Says(driver, "not connected") && !driver.Window.Main.Enabled);
      driver.Window.Close();
    });
  }

  /// The two programs as they are started, with other programs in their place.
  static void DriverFiles() {
    OnUiThread(() => {
      var driver = new UsbDriver(Path.Combine(folder, "none.exe"), true);
      Check("no program: no window, and a line in the log", Quiet(driver) && Count("USB driver: could not run") == 1);
      string exe = Path.Combine(folder, "locked.exe");
      File.Copy(Path.Combine(Environment.SystemDirectory, "hostname.exe"), exe);
      driver = new UsbDriver(exe, true);
      Check("the exit code is the answer", driver.Look() == 0);
      int changed = 0;
      using (var watch = new DeviceWatch(() => changed++)) {
        SendMessage(watch.Handle, 0x219, (IntPtr)7, IntPtr.Zero);
        SendMessage(watch.Handle, 0x219, (IntPtr)0x18, IntPtr.Zero);
        Check("hears of a device", changed == 1);
      }
    });
  }

  // The real processes, with the fake server.

  static void FirstStart() {
    int asked = Count("fake: asked for a model");
    string data = NewFolder("first");
    var server = new WheelServer { Silent = true };
    Setup setup = WheelSetup(data, server);
    Supervisor s = Run("first", null, 0, setup);
    Check("first TensorRT", Becomes(s, Light.Yellow, "Downloading TensorRT from NVIDIA. 0 of 3 MB", 10) && s.SettingUp && Fakes().Length == 0);
    s.Stop();
    s.Tick();
    Check("cancel", s.State().Light == Light.Grey && !s.SettingUp);
    server.Silent = false;
    s.Start();
    Check("then the model", Becomes(s, Light.Yellow, "Downloading the model. Impala Model v1.3 (December 17, 2026), 300 of 764 MB", 30) && s.SettingUp && s.Progress > 0.3 && s.Progress < 0.5);
    Check("then its preparation", Becomes(s, Light.Yellow, "Preparing model", 10) && s.SettingUp && s.Progress == 0.5);
    Check("then it waits for the comma", Becomes(s, Light.Yellow, "Waiting for the comma", 10) && !s.SettingUp);
    Check("asked once", Count("fake: asked for a model") == asked + 1);
    s.StopAndWait();
    // The real server writes this file.
    UsedBefore(data);
    setup = WheelSetup(data, server);
    setup.Wheel = "http://127.0.0.1:" + FreePort() + "/";
    s = Run("serve", null, 0, setup);
    bool window = false;
    Check("the second start goes straight to work, with no network", Until(() => { window |= s.SettingUp; return s.State().Light == Light.Green; }, 20, s) && !window);
    Check("and asks for no model", Count("fake: asked for a model") == asked + 1);
    s.StopAndWait();
  }

  static void FirstStartFails() {
    Setup setup = WheelSetup(NewFolder("first fails"), new WheelServer());
    string smi = setup.NvidiaSmi;
    setup.NvidiaSmi = Path.Combine(folder, "none.exe");
    Supervisor s = Run("nomodel", null, 0, setup);
    Check("no driver", Becomes(s, Light.Red, "Setup stopped. No NVIDIA driver", 10) && s.SettingUp && !s.Wanted && Fakes().Length == 0);
    Check("waits for the user", !Until(() => setup.Working, 1, s));
    setup.NvidiaSmi = smi;
    s.TryAgain();
    Check("the server has no such model, and says why", Becomes(s, Light.Red, "not in the model index", 30) && s.State().Detail.Contains("no network") && s.SettingUp);
    Environment.SetEnvironmentVariable("JETLINK_FAKE", "broken");
    s.TryAgain();
    Check("the download fails", Becomes(s, Light.Red, "the line is dead", 30) && s.SettingUp);
    Environment.SetEnvironmentVariable("JETLINK_FAKE", "first");
    s.TryAgain();
    Check("and works the next time", Becomes(s, Light.Yellow, "Waiting for the comma", 30) && !s.SettingUp);
    s.StopAndWait();
  }

  static int FreePort() {
    var listener = new TcpListener(IPAddress.Loopback, 0);
    listener.Start();
    int port = ((IPEndPoint)listener.LocalEndpoint).Port;
    listener.Stop();
    return port;
  }

  static Supervisor Run(string mode, string exe = null, int port = 0, Setup setup = null) {
    Environment.SetEnvironmentVariable("JETLINK_FAKE", mode);
    balloons.Clear();
    var supervisor = new Supervisor(exe ?? fake, folder, port == 0 ? FreePort() : port, balloons.Add, setup ?? new Setup(folder, folder));
    supervisor.Start();
    return supervisor;
  }

  static bool Until(Func<bool> done, double seconds, Supervisor supervisor = null) {
    double end = Clock.Now + seconds;
    while (Clock.Now < end) {
      if (supervisor != null) supervisor.Tick();
      if (done()) return true;
      Thread.Sleep(50);
    }
    return false;
  }

  static bool Becomes(Supervisor s, Light light, string text, double seconds) {
    if (Until(() => s.State().Light == light && s.State().Line.Contains(text), seconds, s)) return true;
    Console.WriteLine("  last state: " + s.State().Light + ", " + s.State().Line);
    return false;
  }

  static Process[] Fakes() { return Process.GetProcessesByName("jetlink-server"); }
  static int Count(string text, string file = null) {
    // Shared, or the app could not write its log in this moment.
    using (var reader = new StreamReader(new FileStream(file ?? Log.File, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)))
      return reader.ReadToEnd().Split(new[] { text }, StringSplitOptions.None).Length - 1;
  }

  static void ServeCrashStop() {
    Supervisor s = Run("serve");
    Check("yellow while starting", s.State().Light == Light.Yellow);
    Check("green, signed in, with the model's name", Becomes(s, Light.Green, "Fake Model, 17.4 ms", 20));
    Check("knows the comma is there", s.CommaConnected);
    Check("one server", Fakes().Length == 1);
    Check("no password in the log", Count(s.PagePassword()) == 0);

    Fakes()[0].Kill();
    Check("red after a crash", Becomes(s, Light.Red, "stopped by itself", 5));
    Check("one balloon", balloons.Count == 1);
    Check("still awake for the restart", s.CommaConnected);
    Check("green again", Becomes(s, Light.Green, "on time", 20));
    Fakes()[0].Kill();
    Check("waits longer the second time", Becomes(s, Light.Red, "Next try in 2 s", 5));
    Check("no second balloon", balloons.Count == 1);
    Check("green again", Becomes(s, Light.Green, "on time", 20));

    int before = Count("fake: clean stop");
    s.Stop();
    Check("yellow while stopping", s.State().Line == "Stopping");
    Check("grey when stopped", Becomes(s, Light.Grey, "Stopped", 9));
    Check("by Ctrl+C, not killed", Until(() => Count("fake: clean stop") == before + 1, 3) && Count("exit code 0") == 1 && Count("killing it") == 0);
    Check("stays stopped", !Until(() => Fakes().Length > 0, 3, s));
    s.Start();
    Check("starts again and hears Ctrl+C again", Becomes(s, Light.Green, "on time", 20));
    s.Stop();
    s.Start();
    Check("Start during a stop starts a new one", Until(() => Count("exit code 0") == 2, 9, s) && Becomes(s, Light.Green, "on time", 20) && balloons.Count == 1);
    for (int crash = 1; crash <= 6; crash++) {
      Check("connected before crash " + crash, Until(() => s.CommaConnected && Fakes().Length == 1, 45, s));
      Fakes()[0].Kill();
      Until(() => Fakes().Length == 0, 5);
      s.Tick();
    }
    Check("six crashes in a row no longer keep the computer awake", s.State().Line.Contains("Next try in 32 s") && !s.CommaConnected);
    s.StopAndWait();
    Check("no server left", Fakes().Length == 0);
  }

  static void ModelChanges() {
    int asked = Count("fake: asked for the list");
    Supervisor s = Run("models");
    Check("name, version and date", Becomes(s, Light.Green, "on time. Fake Model v1.1 (November 20, 2026), 17.4 ms", 20));
    Check("also by itself", s.Model() == "Fake Model v1.1 (November 20, 2026)");
    Check("follows a change", Becomes(s, Light.Green, "on time. Other Model v1.3 (December 17, 2026), ", 20) && s.Model() == "Other Model v1.3 (December 17, 2026)");
    Check("asked once for both", Count("fake: asked for the list") == asked + 1);
    Check("one that is not listed", Becomes(s, Light.Green, "on time. Model 22222222, ", 20));
    Check("asked once more, not again", !Until(() => Count("fake: asked for the list") > asked + 2, 5, s) && Count("fake: asked for the list") == asked + 2);
    s.StopAndWait();
    Check("no name when stopped", s.Model() == null);
    int errors = Count("list of models: no network");
    s = Run("serve");
    Check("no network for the list is logged", Until(() => Count("list of models: no network") == errors + 1, 20, s));
    Check("and stays green, with the server's own name", Becomes(s, Light.Green, "on time. Fake Model, ", 5));
    s.StopAndWait();
  }

  static void Freeze() {
    Supervisor s = Run("freeze");
    Check("green first", Becomes(s, Light.Green, "on time", 20));
    Check("yellow when the frames stop", Becomes(s, Light.Yellow, "no frames", 6));
    s.StopAndWait();
  }

  static void Unplug() {
    Supervisor s = Run("unplug");
    Check("green first", Becomes(s, Light.Green, "on time", 20));
    Check("yellow when the comma goes", Becomes(s, Light.Yellow, "Waiting for the comma", 10));
    Check("one balloon, and the computer may sleep", balloons.Count == 1 && balloons[0].Contains("lost") && !s.CommaConnected);
    s.StopAndWait();
  }

  static void Network() {
    Supervisor s = Run("network");
    Check("green, and says how", Becomes(s, Light.Green, "Serving over network cable, frames on time", 20) && s.OnNetwork && s.CommaConnected);
    s.StopAndWait();
    Check("not when stopped", !s.OnNetwork);
    s = Run("serve");
    Check("nor over USB", Becomes(s, Light.Green, "Serving, frames on time", 20) && !s.OnNetwork);
    s.StopAndWait();
  }

  static void Deaf() {
    Supervisor s = Run("deaf");
    Check("green first", Becomes(s, Light.Green, "on time", 20));
    s.StopAndWait();
    Check("killed when it does not stop", Count("killing it") == 1 && Fakes().Length == 0);
  }

  static void WrongPassword() {
    string secret = Path.Combine(folder, "web-password.bin");
    File.WriteAllBytes(secret, ProtectedData.Protect(Encoding.UTF8.GetBytes("wrong"), null, DataProtectionScope.CurrentUser));
    Supervisor s = Run("serve");
    Check("red, not green", Becomes(s, Light.Red, "refused the sign-in", 20));
    s.StopAndWait();
    File.WriteAllText(secret, "not encrypted");
    s = Run("serve");
    Check("an unreadable password file is made again", Becomes(s, Light.Green, "on time", 20));
    s.StopAndWait();
  }

  static void CannotStart() {
    Supervisor s = Run("serve", Path.Combine(folder, "jetlink-server.exe"));
    Check("no server program", Becomes(s, Light.Red, "not beside the app", 5));
    s.StopAndWait();
    var other = new TcpListener(IPAddress.Loopback, 0);
    other.Start();
    s = Run("serve", null, ((IPEndPoint)other.LocalEndpoint).Port);
    Check("port in use", Becomes(s, Light.Red, "Another program uses port", 5));
    other.Stop();
    Check("starts once the port is free", Becomes(s, Light.Green, "on time", 20));
    s.StopAndWait();
  }

  /// The app takes a folder lib\tensorrt beside its own as TensorRT and downloads none.
  static void HaveTensorRT() { Directory.CreateDirectory(Path.Combine(Path.GetDirectoryName(Path.GetDirectoryName(fake)), "lib", "tensorrt")); }

  static Process StartApp(string exe, string arguments = "") { return Process.Start(new ProcessStartInfo(exe, arguments) { UseShellExecute = false }); }

  /// The first start of the app itself, then --quit.
  static void AskedToQuit() {
    string data = NewFolder("app"), exe = Path.Combine(Path.GetDirectoryName(fake), "JetlinkTray.exe"), log = Path.Combine(data, "Jetlink", "tray.log");
    Environment.SetEnvironmentVariable("JETLINK_FAKE", "first");
    Environment.SetEnvironmentVariable("LOCALAPPDATA", data);
    HaveTensorRT();
    using (Process app = StartApp(exe)) {
      Check("a first start shows the window", Until(() => { app.Refresh(); return app.MainWindowTitle == "Jetlink setup"; }, 20));
      Check("until the model is ready", Until(() => Count("state: Yellow, Waiting for the comma", log) == 1, 30) && Until(() => { app.Refresh(); return app.MainWindowTitle != "Jetlink setup"; }, 5));
      using (Process second = StartApp(exe)) {
        Until(() => { second.Refresh(); return second.MainWindowTitle == "Jetlink"; }, 15);
        using (Process quit = StartApp(exe, "--quit")) Check("--quit ends with 0", quit.WaitForExit(16000) && quit.ExitCode == 0);
        Check("the app ended itself, and its server", app.HasExited && app.ExitCode == 0 && second.HasExited && Fakes().Length == 0);
      }
      if (!app.HasExited) app.Kill();
      Check("cleanly", Count("asked to quit", log) == 1 && Count("fake: clean stop", log) == 1 && Count("tray ended", log) == 1);
    }
    using (Process quit = StartApp(exe, "--quit")) Check("--quit with none is 0 at once", quit.WaitForExit(5000) && quit.ExitCode == 0);
    // In the middle of a download or a preparation, and with a server that does not listen.
    foreach (string mode in new[] { "first", "deaf" }) {
      Environment.SetEnvironmentVariable("JETLINK_FAKE", mode);
      using (Process app = StartApp(exe)) {
        int before = Count("asked to quit", log);
        string busy = mode == "first" ? "state: Yellow, Downloading the model" : "state: Green";
        int seen = Count(busy, log);
        Until(() => Count(busy, log) > seen, 20);
        using (Process quit = StartApp(exe, "--quit"))
          Check("--quit while busy, " + mode, Count(busy, log) > seen && quit.WaitForExit(16000) && quit.ExitCode == 0 && app.HasExited && Fakes().Length == 0 && Count("asked to quit", log) == before + 1);
        if (!app.HasExited) app.Kill();
      }
    }
    string deaf = Path.Combine(data, "JetlinkTray.exe");
    File.Copy(Path.Combine(Environment.SystemDirectory, "ping.exe"), deaf);
    using (Process other = Process.Start(new ProcessStartInfo(deaf, "-n 60 127.0.0.1") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true }))
    using (Process quit = StartApp(exe, "--quit")) {
      Check("--quit with one that stays is 1 after 15 s", !quit.WaitForExit(12000) && quit.WaitForExit(8000) && quit.ExitCode == 1 && Count("Jetlink still runs", log) == 1);
      other.Kill();
    }
  }

  static void Quit(Process app) {
    const uint WmQuit = 0x12;
    ProcessThread main = app.Threads.Cast<ProcessThread>().OrderBy(t => t.StartTime).First();
    Check("asked to quit", PostThreadMessage(main.Id, WmQuit, IntPtr.Zero, IntPtr.Zero));
    Check("quits with 0", app.WaitForExit(15000) && app.ExitCode == 0);
  }

  static void RealServer() {
    Environment.SetEnvironmentVariable("LOCALAPPDATA", folder);
    string exe = Path.Combine(Path.GetDirectoryName(fake), "JetlinkTray.exe"), log = Path.Combine(folder, "Jetlink", "tray.log");
    UsedBefore(Path.GetDirectoryName(log));
    HaveTensorRT();
    using (Process app = Process.Start(new ProcessStartInfo(exe) { UseShellExecute = false })) {
      Check("yellow, waiting for the comma", Until(() => File.Exists(log) && Count("state: Yellow, Waiting for the comma", log) == 1, 60));
      Thread.Sleep(5000);
      Check("the server says it waits, once", Count("waiting for a jetlink gadget at 1209:0001", log) == 1);
      int refused = Count("cannot reach 169.254.60.1:5599 yet", log);
      Check("and tries the network cable, with few lines: " + refused, refused >= 1 && refused <= 3);
      Check("the server is up", Count("jetlink-server is serving", log) == 1 && Fakes().Length == 1);
      Check("the app signed in", Count("web page on port 5600, with sign-in", log) == 1 && Count("status: ", log) == 0);
      Check("never red", Count("state: Red", log) == 0);
      Quit(app);
    }
    Check("a clean stop, not a kill", Count("stopped the server", log) == 1 && Count("stopped the web page", log) == 1
      && Count("exit code 0", log) == 1 && Count("killing it", log) == 0 && Fakes().Length == 0);
    Console.WriteLine(File.ReadAllText(log));
  }

  /// JetlinkTray.exe itself, with its files in the test's folder.
  static void App() {
    Environment.SetEnvironmentVariable("JETLINK_FAKE", "serve");
    Environment.SetEnvironmentVariable("LOCALAPPDATA", folder);
    string exe = Path.Combine(Path.GetDirectoryName(fake), "JetlinkTray.exe"), log = Path.Combine(folder, "Jetlink", "tray.log");
    UsedBefore(Path.GetDirectoryName(log));
    HaveTensorRT();
    Func<int, bool> green = n => Until(() => File.Exists(log) && Count("state: Green", log) >= n, 30);

    using (Process app = Process.Start(new ProcessStartInfo(exe) { UseShellExecute = false })) {
      Check("the app gets green", green(1));
      Check("and logs the model", Until(() => Count("loaded: Fake Model", log) == 1, 5));
      Check("and keeps the computer awake", Count("keeping the computer awake", log) == 1);
      using (Process second = Process.Start(new ProcessStartInfo(exe) { UseShellExecute = false })) {
        Check("a second app only says so", Until(() => { second.Refresh(); return second.MainWindowTitle == "Jetlink"; }, 15) && Fakes().Length == 1);
        second.Kill();
      }
      app.Kill();
      Check("a killed app leaves no server", Until(() => Fakes().Length == 0, 5));
    }
    using (Process app = Process.Start(new ProcessStartInfo(exe) { UseShellExecute = false })) {
      Check("green after that", green(2));
      Quit(app);
      Check("after a clean stop", Count("fake: clean stop", log) == 1 && Count("tray ended", log) == 1 && Fakes().Length == 0);
      if (failed > 0) Console.WriteLine(File.ReadAllText(log));
    }
  }
}
