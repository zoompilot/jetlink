// The Windows tray app: starts jetlink-server.exe from its own folder, starts
// it again after a crash, and shows what it is doing. C# 5 on .NET Framework
// 4.8, so the compiler that comes with Windows builds it (build.cmd).
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Win32;

[assembly: AssemblyTitle("Jetlink")]
[assembly: TargetFramework(".NETFramework,Version=v4.8")]

enum Light { Grey, Yellow, Green, Red }

/// What the icon and the menu show. Text stays the same while numbers change.
sealed class State {
  public readonly Light Light;
  public readonly string Text, Detail;
  public State(Light light, string text, string detail = "") { Light = light; Text = text; Detail = detail; }
  public string Line { get { return Detail == "" ? Text : Text + ". " + Detail; } }
  /// NotifyIcon throws on more than 63 characters: no model's date, and cut between two words.
  public string Tooltip {
    get {
      string s = "Jetlink: " + Regex.Replace(Line, @" \([A-Za-z]+ \d{1,2}, \d{4}\)", "");
      return s.Length <= 63 ? s : s.Substring(0, s.LastIndexOf(' ', 60)).TrimEnd(',') + "...";
    }
  }
}

/// What the server's event stream (docs/control-protocol.md) has said since
/// the server started. The reader's thread writes it and the UI thread reads
/// it, both under its lock.
sealed class Status {
  /// Seconds after which a frame report, sent once a second, is too old.
  public const double Fresh = 3;
  /// The status page's own frame budget.
  const double BudgetMs = 50;

  public readonly double Started;
  public bool Open, Refused;
  public double LastContact = double.NegativeInfinity;
  public string Link, LinkDetail, CatalogError;
  string medium;
  string server, engine, engineDetail, sha;
  string download, downloadDetail;
  double downloaded, downloadSize;
  /// The default model is still to come: asked for by this app, gone once an engine is ready.
  public bool WantsModel, Listed;
  public string ModelProblem;
  double frac = double.NaN, fps, mean, p99, slow, statsAt = double.NegativeInfinity;
  /// Names by the whole sha256: the server's own records, and the model index.
  readonly Dictionary<string, string> names = new Dictionary<string, string>(), listed = new Dictionary<string, string>();

  public Status(double started) { Started = started; }

  /// One event. `unixNow` is compared with the event's own time, because a
  /// new stream begins with up to two minutes of old frame reports.
  public void Apply(string json, double now, double unixNow) {
    var e = new JavaScriptSerializer { MaxJsonLength = 1 << 26 }.DeserializeObject(json) as Dictionary<string, object>;
    if (e == null) throw new ArgumentException("not a JSON object");
    switch (Str(e, "event")) {
      case "server": server = Str(e, "state"); break;
      case "link": Link = Str(e, "state"); LinkDetail = Str(e, "detail"); medium = Str(e, "medium"); break;
      case "engine":
        engine = Str(e, "state");
        engineDetail = Str(e, "detail");
        sha = Str(e, "sha256");
        frac = Num(e, "frac");
        if (engine == "ready") WantsModel = false;
        break;
      case "inventory": Names(e, names); break;
      case "catalog":
        Names(e, listed);
        CatalogError = Str(e, "error");
        Listed = true;
        break;
      case "download":
        if (Str(e, "sha256") != Setup.ModelSha256) break;
        download = Str(e, "state");
        downloadDetail = Str(e, "detail");
        downloaded = Num(e, "bytes");
        downloadSize = Num(e, "total");
        break;
      case "stats":
        // NaN compares false, so a report with no time is dropped too.
        double age = unixNow - Num(e, "t");
        if (!(Math.Abs(age) <= Fresh)) break;
        statsAt = now - Math.Max(age, 0);
        fps = Num(e, "fps");
        slow = Num(e, "slow");
        var served = Get(e, "served_ms") as Dictionary<string, object>;
        mean = Num(served, "mean");
        p99 = Num(served, "p99");
        break;
    }
  }

  static void Names(Dictionary<string, object> e, Dictionary<string, string> into) {
    // Backwards, so that of two rows with one sha256 the first wins, as in the server.
    foreach (object item in (Get(e, "models") as object[] ?? new object[0]).Reverse()) {
      var model = item as Dictionary<string, object>;
      string id = Str(model, "sha256"), name = Str(model, "name");
      if (id != null && !string.IsNullOrEmpty(name)) into[id] = name;
    }
  }

  /// The name of the model that is loaded; null with none, or when the server does not say.
  public string Loaded(double now) {
    return engine == "ready" && sha != null && (Open || now - LastContact <= Fresh) ? Model : null;
  }
  /// The loaded model's sha256 while the model index has not named it.
  public string Unlisted { get { return engine == "ready" && sha != null && !listed.ContainsKey(sha) ? sha : null; } }

  /// The comma is connected over the network cable. The server dials no other address than the comma's on it.
  public bool OnNetwork { get { return Link == "connected" && medium == "tcp"; } }

  /// 0 to 1 for the window's bar, NaN when not known.
  public double Progress { get { return engine == "building" || engine == "loading" ? frac : download == "progress" ? downloaded / downloadSize : double.NaN; } }

  public State Judge(double now) {
    if (Refused) return new State(Light.Red, "Status unknown, the server refused the sign-in", "See the log");
    double silent = now - LastContact;
    if (!Open && silent > Fresh) {
      if (double.IsInfinity(silent) && now - Started < 60) return new State(Light.Yellow, "Starting");
      return new State(silent < 10 ? Light.Yellow : Light.Red, "Status unknown, the server does not answer");
    }
    if (server == "stopping") return new State(Light.Yellow, "Stopping");
    if (engine == "failed") return new State(Light.Red, "Model failed", engineDetail ?? "");
    if (engine == "building" || engine == "loading") {
      string percent = double.IsNaN(frac) ? "progress unknown" : Math.Round(frac * 100) + "%";
      return new State(Light.Yellow, engine == "building" ? "Preparing model" : "Loading model", Model + ", " + percent);
    }
    if (WantsModel) {
      if (download == "failed" || download == "cancelled") return new State(Light.Red, "The model was not downloaded", string.IsNullOrEmpty(downloadDetail) ? download : downloadDetail);
      if (ModelProblem != null) return new State(Light.Red, "The model was not downloaded", ModelProblem);
      if (download == "progress") return new State(Light.Yellow, "Downloading the model", Setup.ModelName + ", " + Setup.Megabytes(downloaded, downloadSize));
      return new State(Light.Yellow, "Asking for the model", Setup.ModelName);
    }
    if (Link == null) return new State(Light.Yellow, "Comma connection unknown");
    // Server.swift's words, with what to do: no driver, or another program has it.
    if (Link == "waiting" && LinkDetail != null && LinkDetail.StartsWith("could not open the gadget: "))
      return new State(Light.Red, "The comma cannot be opened", LinkDetail.Substring(27));
    if (Link != "connected") return new State(Light.Yellow, "Waiting for the comma", Model);
    string cable = OnNetwork ? " over network cable" : "";
    if (now - statsAt > Fresh) return new State(Light.Yellow, "Comma connected" + cable + ", no frames now", Model);
    string detail = Model + ", " + Show(mean, " ms a frame") + ", " + Show(fps, " fps");
    if (slow > 0 || p99 > BudgetMs) return new State(Light.Red, "Slow frames" + cable, detail);
    // The comma sends 20 a second; under 18 some are missing or it just began.
    if (fps < 18) return new State(Light.Yellow, "Comma connected" + cable + ", some frames missing", detail);
    // Green only for numbers that are there and good: NaN fails here.
    if (slow == 0 && p99 <= BudgetMs && fps >= 18) return new State(Light.Green, "Serving" + cable + ", frames on time", detail);
    return new State(Light.Yellow, "Comma connected" + cable + ", frame times unknown", detail);
  }

  string Model {
    get {
      string name;
      if (engine == "none") return "No model in use";
      if (sha == null) return "Model unknown";
      return listed.TryGetValue(sha, out name) || names.TryGetValue(sha, out name) ? name : "Model " + sha.Substring(0, Math.Min(8, sha.Length));
    }
  }

  static string Show(double value, string unit) {
    return (double.IsNaN(value) ? "unknown" : value.ToString("0.0", CultureInfo.InvariantCulture)) + unit;
  }
  static object Get(Dictionary<string, object> o, string key) {
    object value;
    return o != null && o.TryGetValue(key, out value) ? value : null;
  }
  public static string Str(Dictionary<string, object> o, string key) { return Get(o, key) as string; }
  static double Num(Dictionary<string, object> o, string key) {
    object v = Get(o, key);
    return v is int || v is long || v is decimal || v is double ? Convert.ToDouble(v, CultureInfo.InvariantCulture) : double.NaN;
  }
}

/// Follows one server process's event stream on 127.0.0.1 on its own thread,
/// signing in with the page's password as a browser does.
sealed class StatusReader {
  public readonly Status Status;
  readonly string site, password;
  readonly Setup setup;
  volatile bool ended;
  readonly HashSet<string> asked = new HashSet<string>();
  string cookie, lastProblem, catalogProblem;

  public StatusReader(int port, string password, Setup setup) {
    site = "http://127.0.0.1:" + port;
    this.password = password;
    this.setup = setup;
    Status = new Status(Clock.Now) { WantsModel = setup.NeedsModel() };
    new Thread(Run) { IsBackground = true, Name = "status" }.Start();
  }

  public void End() { ended = true; }

  void Run() {
    while (!ended) {
      string problem = "the stream ended";
      try { Follow(); } catch (Exception e) { problem = e.Message; }
      lock (Status) Status.Open = false;
      if (ended) return;
      if (problem != lastProblem) Log.Write("status: " + problem);
      lastProblem = problem;
      if (Status.Refused) return;
      Thread.Sleep(1000);
    }
  }

  void Follow() {
    using (WebResponse response = Events())
    using (var reader = new StreamReader(response.GetResponseStream(), Encoding.UTF8)) {
      if (cookie == null) Log.Write("status: the server asked for no sign-in, so it could not use web-auth.json and its page is read-only. " +
        "To repair this: Stop, delete web-password.bin beside this log, Start.");
      lastProblem = null;
      string line;
      while ((line = reader.ReadLine()) != null && !ended) {
        lock (Status) {
          Status.Open = true;
          Status.LastContact = Clock.Now;
          if (!line.StartsWith("data: ")) continue;
          try {
            Status.Apply(line.Substring(6), Clock.Now, (DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalSeconds);
            // On a thread of its own, so a slow answer never holds up the frame reports.
            if (Status.Unlisted != null && asked.Add(Status.Unlisted)) ThreadPool.QueueUserWorkItem(_ => AskCatalog());
            // The server downloads only a model that its list has.
            if (Status.WantsModel && asked.Add("list")) ThreadPool.QueueUserWorkItem(_ => AskCatalog());
            if (Status.WantsModel && Status.Listed && asked.Add("model")) ThreadPool.QueueUserWorkItem(_ => AskModel());
            if (Status.CatalogError != null && Status.CatalogError != catalogProblem) Log.Write("status: the server could not get the list of models: " + Status.CatalogError);
            catalogProblem = Status.CatalogError;
          } catch (Exception e) {
            if (!(e is ArgumentException || e is InvalidOperationException)) throw;
            Log.Write("status: skipped an event that cannot be read: " + e.Message);
          }
        }
      }
    }
  }

  WebResponse Events() {
    try {
      return Request("/events").GetResponse();
    } catch (WebException e) {
      if (Code(e) != 401) throw;
    }
    SignIn();
    return Request("/events").GetResponse();
  }

  /// The list with the models' names comes as an event. The server fetches it
  /// only when it has none or one over an hour old.
  void AskCatalog() {
    try {
      using (Post("/api/command", new { cmd = "catalog" }).GetResponse()) { }
    } catch (Exception e) {
      if (ended) return;
      Log.Write("status: the server did not take the request for the list of models: " + e.Message);
      lock (Status) Status.ModelProblem = e.Message;
    }
  }

  /// The server downloads the default model, prepares it, and keeps it as the model picked.
  void AskModel() {
    try {
      // The comma may have named its own model since.
      if (!setup.NeedsModel()) {
        lock (Status) Status.WantsModel = false;
        return;
      }
      Log.Write("asking for " + Setup.ModelName);
      using (Post("/api/command", new { cmd = "prepare", sha256 = Setup.ModelSha256, @ref = Setup.ModelRef }).GetResponse()) { }
    } catch (Exception e) {
      if (ended) return;
      string why = e.Message;
      var web = e as WebException;
      if (web != null && web.Response != null)
        using (var reader = new StreamReader(web.Response.GetResponseStream())) why = Reason(reader.ReadToEnd()) ?? why;
      Log.Write("status: the server did not take the request for the model: " + why);
      lock (Status) Status.ModelProblem = why + (Status.CatalogError == null ? "" : ". The list of models: " + Status.CatalogError);
    }
  }

  /// The "error" of the server's reply, or null.
  static string Reason(string reply) {
    try {
      return Status.Str(new JavaScriptSerializer().DeserializeObject(reply) as Dictionary<string, object>, "error");
    } catch (ArgumentException e) {
      Log.Write("status: a reply that cannot be read: " + e.Message);
      return null;
    }
  }

  void SignIn() {
    HttpWebRequest request = Post("/api/login", new { password = password });
    try {
      using (WebResponse response = request.GetResponse()) cookie = (response.Headers["Set-Cookie"] ?? "").Split(';')[0];
    } catch (WebException e) {
      if (Code(e) != 401) throw;
      // Not tried again: wrong tries would hold up the browser's sign-in too.
      lock (Status) Status.Refused = true;
      throw new InvalidOperationException("the page's password was changed. For a new one: Stop, delete web-password.bin beside this log, Start.");
    }
  }

  HttpWebRequest Post(string path, object fields) {
    HttpWebRequest request = Request(path);
    request.Method = "POST";
    request.ContentType = "application/json";
    request.Headers["X-Jetlink"] = "1";
    byte[] body = Encoding.UTF8.GetBytes(new JavaScriptSerializer().Serialize(fields));
    using (Stream stream = request.GetRequestStream()) stream.Write(body, 0, body.Length);
    return request;
  }

  HttpWebRequest Request(string path) {
    var request = (HttpWebRequest)WebRequest.Create(site + path);
    request.Proxy = null;
    request.KeepAlive = false;
    request.AllowAutoRedirect = false;
    request.ServicePoint.Expect100Continue = false;
    request.Timeout = 5000;
    // The server sends a keepalive after 15 quiet seconds.
    request.ReadWriteTimeout = 20000;
    if (cookie != null) request.Headers["Cookie"] = cookie;
    return request;
  }

  static int Code(WebException e) {
    using (var response = e.Response as HttpWebResponse) return response == null ? 0 : (int)response.StatusCode;
  }
}

/// Runs the server. Every call comes from one thread; Tick does the waiting.
sealed class Supervisor {
  public const string ServerName = "jetlink-server.exe";
  /// The comma's own address on a network cable between it and this computer.
  const string CommaAddress = "169.254.60.1";
  const double StopSeconds = 10;

  readonly string exe, folder;
  readonly int port;
  readonly Action<string> warn;
  readonly Setup setup;
  readonly IntPtr job;
  Process process;
  StatusReader reader;
  bool wanted, stopping, wasConnected;
  double startedAt, stopBy, restartAt;
  int failures;
  string failure;

  /// `folder` holds the password files; `warn` shows a balloon. The server starts once `setup` is ready.
  public Supervisor(string exe, string folder, int port, Action<string> warn, Setup setup) {
    this.exe = exe;
    this.folder = folder;
    this.port = port;
    this.warn = warn;
    this.setup = setup;
    job = Native.KillOnCloseJob();
  }

  public bool Wanted { get { return wanted; } }
  /// Something is missing and on its way, or could not be had: the window's time.
  public bool SettingUp { get; private set; }
  public double Progress {
    get {
      if (process == null || stopping) return setup.Progress;
      lock (reader.Status) return reader.Status.Progress;
    }
  }
  /// The last the server said; kept over a crash until it says otherwise, but
  /// not for a server that crashed six times in a row, about a minute.
  public bool CommaConnected { get { return wanted && wasConnected && failures < 6; } }

  /// The comma uses the network cable, so nothing is missing on USB.
  public bool OnNetwork {
    get {
      if (process == null || stopping) return false;
      lock (reader.Status) return reader.Status.OnNetwork;
    }
  }

  /// 1, 2, 4 ... 60 seconds.
  public static double RestartDelay(int failures) { return Math.Min(60, Math.Pow(2, failures - 1)); }

  public void Start() {
    wanted = true;
    failures = 0;
    failure = setup.Problem = null;
    restartAt = Clock.Now;
  }

  /// Start after a failure, also when the server runs. `source`: first copy the models from this old folder.
  public void TryAgain(string source = null) {
    Stop();
    if (source != null) setup.CopyFrom(source);
    Start();
  }

  public void Stop() {
    wanted = wasConnected = false;
    setup.Cancel();
    if (process == null || stopping) return;
    stopping = true;
    stopBy = Clock.Now + StopSeconds;
    reader.End();
    Log.Write("stopping the server");
    if (!process.HasExited && !Native.CtrlC(process.Id)) {
      Log.Write("could not send Ctrl+C to the server: " + new Win32Exception().Message);
      stopBy = Clock.Now;
    }
  }

  /// For the app's end: returns when the server is gone.
  public void StopAndWait() {
    Stop();
    while (process != null) {
      Tick();
      Thread.Sleep(20);
    }
  }

  public void Tick() {
    if (process != null && process.HasExited) Exited();
    if (process != null && stopping && Clock.Now > stopBy) {
      Log.Write("the server did not stop in time, killing it");
      stopBy = double.PositiveInfinity;
      try { process.Kill(); } catch (InvalidOperationException) { Log.Write("it had just stopped"); }
    }
    if (setup.Problem != null) wanted = false;
    if (process == null && wanted && !setup.Ready) setup.Begin();
    if (process == null && wanted && setup.Ready && Clock.Now >= restartAt) Launch();
    // Kept between the steps and over a crash, so the window does not flicker.
    if (setup.Problem != null || wanted && setup.Working) SettingUp = true;
    else if (!wanted) SettingUp = false;
    if (process == null || stopping) return;
    string link;
    lock (reader.Status) {
      link = reader.Status.Link;
      SettingUp = reader.Status.WantsModel;
    }
    if (link == null) return;
    if (wasConnected && link != "connected") {
      Log.Write("the link to the comma was lost");
      warn("The link to the comma was lost.");
    }
    wasConnected = link == "connected";
  }

  public State State() {
    if (stopping) return new State(Light.Yellow, "Stopping");
    if (process != null) lock (reader.Status) return reader.Status.Judge(Clock.Now);
    if (setup.Problem != null) return new State(Light.Red, "Setup stopped", setup.Problem);
    if (!wanted) return new State(Light.Grey, "Stopped");
    if (setup.Working) return new State(Light.Yellow, setup.Step, setup.Detail);
    if (failure == null) return new State(Light.Yellow, "Starting");
    return new State(Light.Red, failure, "Next try in " + Math.Ceiling(Math.Max(0, restartAt - Clock.Now)) + " s");
  }

  /// The loaded model's name, or null.
  public string Model() {
    if (process == null || stopping) return null;
    lock (reader.Status) return reader.Status.Loaded(Clock.Now);
  }

  void Exited() {
    int code = process.ExitCode;
    Log.Write("the server ended with exit code " + code);
    reader.End();
    process.Dispose();
    process = null;
    if (stopping) { stopping = false; return; }
    if (Clock.Now - startedAt >= 60) failures = 0;
    Failed("The server stopped by itself, exit code " + code);
  }

  void Failed(string why) {
    failure = why;
    failures++;
    restartAt = Clock.Now + RestartDelay(failures);
    Log.Write(why + ". Next try in " + RestartDelay(failures) + " s");
    if (failures == 1) warn(why + ". Jetlink tries again.");
  }

  void Launch() {
    try {
      // Else the sign-in below would hand the password to that program.
      if (IPGlobalProperties.GetIPGlobalProperties().GetActiveTcpListeners().Any(l => l.Port == port))
        throw new InvalidOperationException("Another program uses port " + port);
      string password = PagePassword();
      Process p = Spawn("serve --usb --dial " + CommaAddress + " --status-port " + port + " --web-auth \"" + AuthFile + "\" --tensorrt-libs \"" + setup.Libraries + "\"");
      p.OutputDataReceived += (s, e) => { if (e.Data != null) Log.Write("server: " + e.Data); };
      p.BeginOutputReadLine();
      process = p;
      startedAt = Clock.Now;
      reader = new StatusReader(port, password, setup);
      Log.Write("started the server, process " + p.Id);
    } catch (Exception e) {
      Log.Write("start failed: " + e);
      Failed("The server cannot start: " + e.Message);
    }
  }

  Process Spawn(string arguments) {
    if (!File.Exists(exe)) throw new FileNotFoundException(ServerName + " is not beside the app");
    Native.HearCtrlC();
    Process p = Process.Start(new ProcessStartInfo(exe, arguments) {
      UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = Path.GetDirectoryName(exe),
      RedirectStandardOutput = true, RedirectStandardError = true,
      StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8,
    });
    // shortcut: a server is outside the job for the moment between these two calls, start it suspended if that ever matters
    if (!Native.AssignProcessToJobObject(job, p.Handle)) {
      var error = new Win32Exception();
      if (!p.HasExited) {
        p.Kill();
        throw error;
      }
    }
    p.ErrorDataReceived += (s, e) => { if (e.Data != null) Log.Write("server: " + e.Data); };
    p.BeginErrorReadLine();
    return p;
  }

  string AuthFile { get { return Path.Combine(folder, "web-auth.json"); } }

  /// The web page's password. The server makes it once, with its own command,
  /// and keeps only a hash; this app keeps it encrypted for this Windows user.
  public string PagePassword() {
    string secret = Path.Combine(folder, "web-password.bin");
    if (File.Exists(secret) && File.Exists(AuthFile)) {
      try {
        return Encoding.UTF8.GetString(ProtectedData.Unprotect(File.ReadAllBytes(secret), null, DataProtectionScope.CurrentUser));
      } catch (CryptographicException e) {
        Log.Write("web-password.bin cannot be read, making a new password: " + e.Message);
      }
    }
    File.Delete(secret);
    using (Process p = Spawn("web-password --generate --file \"" + AuthFile + "\"")) {
      var output = p.StandardOutput.ReadToEndAsync();
      if (!output.Wait(30000) || !p.WaitForExit(5000)) {
        p.Kill();
        throw new TimeoutException("making the page's password took too long");
      }
      string password = output.Result.Trim();
      if (p.ExitCode != 0 || password == "") throw new InvalidOperationException("the server could not make the page's password, exit code " + p.ExitCode);
      File.WriteAllBytes(secret, ProtectedData.Protect(Encoding.UTF8.GetBytes(password), null, DataProtectionScope.CurrentUser));
      Log.Write("made a new password for the status page");
      return password;
    }
  }
}

/// One file of NVIDIA's wheel, which is a zip: `Packed` bytes of deflate at
/// `Offset`, and the size and sha256 of the file that comes out.
sealed class WheelFile {
  public readonly string Name, Sha256;
  public readonly long Offset, Packed, Size;
  public WheelFile(string name, long offset, long packed, long size, string sha256) { Name = name; Offset = offset; Packed = packed; Size = size; Sha256 = sha256; }
}

/// What the server needs and a new PC has not got: NVIDIA's TensorRT for this
/// GPU, and the default model. The model is the server's to download
/// (StatusReader asks for it). Runs on a thread of its own; the UI thread
/// calls everything else.
sealed class Setup {
  /// The default model of a new PC. This is the one place that names it.
  public const string ModelName = "Impala Model v1.3 (December 17, 2026)",
    ModelRef = "3ebd4a0ed5f61942aa27f1f69739547b371191b2",
    ModelSha256 = "1c0b59d6b9e5a499cf491bdd7020303f30bd2b022a5fba68ca57d42f4cb2627d";

  /// The version the server is built for (install.sh's PC_TRT). A new version
  /// needs new numbers below: the file's place in the wheel, and its sha256.
  const string TensorRT = "11.3.0.99";
  public string Wheel = "https://pypi.nvidia.com/tensorrt-cu13-libs/tensorrt_cu13_libs-11.3.0.99-py3-none-win_amd64.whl";
  public WheelFile[] Common = {
    new WheelFile("LICENSE.txt", 1924, 14742, 47141, "c86915fd95bbefbdda3135aace3e6ad6b4612846dcbdbc5d2f5a38b139dd88b4"),
    new WheelFile("nvonnxparser_11.dll", 165628842, 923535, 2290288, "150c082c091da388502b15adf6301025f20552008cc82da1d58646f47115e029"),
    new WheelFile("nvinfer_plugin_11.dll", 1173974924, 18740132, 45631600, "2fbe3bb8329e0de581a7b72c63d7afbbc915a643d93ecbf14af16cc21af08e2b"),
    new WheelFile("nvinfer_11.dll", 1192715114, 201906837, 401707120, "f8af3a6d0ebffe3a2e1d7a3f68a23d49ee1087085f30e15107c15242285e3580"),
  };
  /// By CUDA compute capability (developer.nvidia.com/cuda-gpus): GTX 16 and RTX 20, RTX 30, RTX 40, RTX 50.
  public Dictionary<string, WheelFile> Generations = new Dictionary<string, WheelFile> {
    { "7.5", new WheelFile("nvinfer_builder_resource_sm75_11.dll", 1078291443, 95683416, 118526064, "b17e959ade52993c14d010c714be5bf62e26600a1114810796eab6d03cb69bbe") },
    { "8.6", new WheelFile("nvinfer_builder_resource_sm86_11.dll", 1635948603, 155086062, 180006512, "2a69783206fdb836d72a6126bd8622f893c5373ec5e53a41856b04481c72dcfc") },
    { "8.9", new WheelFile("nvinfer_builder_resource_sm89_11.dll", 1791035449, 163842574, 189048432, "efbbaa176606668f0402c8acc6fffe61e6cbba7ce685155509c0d17766401d73") },
    { "12.0", new WheelFile("nvinfer_builder_resource_sm120_11.dll", 1394622032, 241326491, 269391472, "909611e02f177c5c39ef699095dda5ed03a9d03314a51ff1e9911b1e35f06073") },
  };

  // What the tests replace.
  public string NvidiaSmi = Path.Combine(Environment.SystemDirectory, "nvidia-smi.exe");
  public Func<long> FreeBytes;
  /// Environment.OSVersion says Windows 8 to a program with no manifest.
  public Func<int> WindowsBuild = () => Environment.Is64BitOperatingSystem
    ? Convert.ToInt32(Registry.GetValue(@"HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion", "CurrentBuildNumber", 0)) : 0;
  public double RetrySeconds = 3;

  /// Where the server finds TensorRT.
  public readonly string Libraries;
  readonly string folder;
  readonly bool bundled;
  Thread thread;
  CancellationTokenSource cancel = new CancellationTokenSource();
  string source;
  long done, total;

  /// Everything the server needs to start is here.
  public volatile bool Ready;
  /// Something is missing and being fetched.
  public volatile bool Working;
  public volatile string Step = "Starting", Problem;

  /// `folder` holds all of Jetlink's data. `beside`: a TensorRT that came with
  /// the programs; it is used as it is when it is there.
  public Setup(string folder, string beside) {
    this.folder = folder;
    bundled = Directory.Exists(beside);
    Libraries = bundled ? beside : Path.Combine(folder, "tensorrt", TensorRT);
    FreeBytes = () => new DriveInfo(Path.GetPathRoot(Path.GetFullPath(folder))).AvailableFreeSpace;
  }

  public double Progress { get { long all = Interlocked.Read(ref total); return all == 0 ? double.NaN : (double)Interlocked.Read(ref done) / all; } }
  public string Detail { get { long all = Interlocked.Read(ref total); return all == 0 ? "" : Megabytes(Interlocked.Read(ref done), all); } }
  public static string Megabytes(double done, double total) {
    return (done / 1e6).ToString("0", CultureInfo.InvariantCulture) + " of " + (total / 1e6).ToString("0", CultureInfo.InvariantCulture) + " MB";
  }

  /// No other model was picked, here or on the comma, and the default one was not used yet or is gone.
  public bool NeedsModel() {
    string loaded = ModelIn("last-loaded.json"), picked = ModelIn("pick.json") ?? loaded ?? ModelSha256;
    if (picked != ModelSha256 && picked != ModelRef) return false;
    string start = ModelSha256.Substring(0, 16) + ".";
    return loaded == null || !HasFile("models", start + "onnx") && !HasFile("engines", start + "*.plan");
  }

  bool HasFile(string name, string pattern) {
    string path = Path.Combine(folder, name);
    return Directory.Exists(path) && Directory.EnumerateFiles(path, pattern).Any();
  }

  string ModelIn(string name) {
    string path = Path.Combine(folder, name);
    if (!File.Exists(path)) return null;
    try {
      var marker = new JavaScriptSerializer().DeserializeObject(File.ReadAllText(path)) as Dictionary<string, object>;
      return Status.Str(marker, "sha256") ?? Status.Str(marker, "ref");
    } catch (Exception e) {
      if (!(e is ArgumentException || e is InvalidOperationException)) throw;
      // The server ignores it too.
      Log.Write("setup: " + name + " cannot be read: " + e.Message);
      return null;
    }
  }

  /// Does nothing while a cancelled run still ends.
  public void Begin() {
    if (thread != null && thread.IsAlive) return;
    cancel = new CancellationTokenSource();
    CancellationToken token = cancel.Token;
    string from = source;
    thread = new Thread(() => Run(from, token)) { IsBackground = true, Name = "setup" };
    thread.Start();
  }

  public void Cancel() {
    cancel.Cancel();
    Problem = null;
  }

  /// The next run first copies the models from there.
  public void CopyFrom(string oldData) {
    source = oldData;
    Ready = false;
  }

  void Run(string from, CancellationToken token) {
    Interlocked.Exchange(ref total, 0);
    try {
      if (from != null) Copy(from, token);
      if (!bundled) GetTensorRT(token);
      token.ThrowIfCancellationRequested();
      source = null;
      Ready = true;
    } catch (Exception e) {
      if (token.IsCancellationRequested) {
        Log.Write("setup: cancelled");
      } else {
        Log.Write("setup: " + e);
        Problem = e.Message;
      }
    } finally {
      Working = false;
    }
  }

  // TensorRT.

  bool Have(WheelFile file) {
    // By its size alone: a file gets its name only after its sha256 was right.
    var info = new FileInfo(Path.Combine(Libraries, file.Name));
    return info.Exists && info.Length == file.Size;
  }

  void GetTensorRT(CancellationToken token) {
    bool usable = Common.All(Have) && Generations.Values.Any(Have);
    if (!usable) {
      Step = "Checking this computer";
      Working = true;
      if (WindowsBuild() < 22000) throw new InvalidOperationException("Jetlink needs Windows 11, 64-bit.");
    }
    WheelFile[] missing;
    try {
      missing = Common.Concat(ForThisGpu()).Where(f => !Have(f)).ToArray();
    } catch (Exception e) {
      if (!usable) throw;
      Log.Write("setup: the GPU could not be checked, going on with the TensorRT files that are here: " + e.Message);
      return;
    }
    if (missing.Length == 0) return;
    Working = true;
    long free = FreeBytes();
    if (free < 5000000000) throw new InvalidOperationException("There is not enough free disk space. Jetlink needs 5 GB on " + Path.GetPathRoot(Path.GetFullPath(folder)) + ", " + (free / 1e9).ToString("0.0", CultureInfo.InvariantCulture) + " GB is free.");
    Directory.CreateDirectory(Libraries);
    Interlocked.Exchange(ref done, 0);
    Interlocked.Exchange(ref total, missing.Sum(f => f.Packed));
    Step = "Downloading TensorRT from NVIDIA";
    Log.Write("setup: getting " + string.Join(", ", missing.Select(f => f.Name)));
    long before = 0;
    foreach (WheelFile file in missing) {
      Download(file, before, token);
      Unpack(file, token);
      before += file.Packed;
      Log.Write("setup: got " + file.Name);
    }
  }

  /// The builder files for the NVIDIA GPUs in this computer.
  WheelFile[] ForThisGpu() {
    const string driver = "Get the driver from nvidia.com/drivers, then try again.";
    if (!File.Exists(NvidiaSmi)) throw new InvalidOperationException("No NVIDIA driver was found. Jetlink needs an NVIDIA graphics card, RTX 20 series or newer. " + driver);
    string output;
    using (Process p = Process.Start(new ProcessStartInfo(NvidiaSmi, "--query-gpu=driver_version,compute_cap,name --format=csv,noheader") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true })) {
      var reading = p.StandardOutput.ReadToEndAsync();
      if (!p.WaitForExit(20000) || !reading.Wait(5000)) {
        if (!p.HasExited) p.Kill();
        throw new TimeoutException("The NVIDIA driver does not answer. Restart the computer, then try again.");
      }
      output = reading.Result.Trim();
      if (p.ExitCode != 0) throw new InvalidOperationException("The NVIDIA driver reports a problem: " + output);
    }
    Log.Write("setup: GPU: " + output);
    string[][] gpus = output.Split('\n').Select(l => l.Split(new[] { ',' }, 3).Select(c => c.Trim()).ToArray()).ToArray();
    int version;
    if (gpus.Any(g => g.Length != 3) || !int.TryParse(gpus[0][0].Split('.')[0], out version)) throw new InvalidOperationException("The NVIDIA driver gave an answer that Jetlink does not know: " + output);
    if (version < 580) throw new InvalidOperationException("The NVIDIA driver is version " + gpus[0][0] + ". Jetlink needs version 580 or newer. " + driver);
    WheelFile[] files = gpus.Where(g => Generations.ContainsKey(g[1])).Select(g => Generations[g[1]]).Distinct().ToArray();
    if (files.Length == 0) throw new InvalidOperationException("Jetlink does not know this graphics card: " + gpus[0][2] + ", compute capability " + gpus[0][1] + ". It works with the NVIDIA GTX 16 and the RTX 20, 30, 40 and 50 series.");
    return files;
  }

  /// The packed bytes, into a file that a later try goes on with.
  void Download(WheelFile file, long before, CancellationToken token) {
    string packed = Path.Combine(Libraries, file.Name + ".packed.part");
    int failures = 0;
    while (true) {
      token.ThrowIfCancellationRequested();
      long have = Length(packed);
      if (have > file.Packed) {
        File.Delete(packed);
        have = 0;
      }
      Interlocked.Exchange(ref done, before + have);
      if (have == file.Packed) return;
      try {
        Fetch(file, packed, have, before, token);
      } catch (WebException e) {
        token.ThrowIfCancellationRequested();
        failures = Length(packed) > have ? 1 : failures + 1;
        if (failures == 5 || e.Status == WebExceptionStatus.ProtocolError)
          throw new InvalidOperationException("The download from NVIDIA stopped: " + e.Message.TrimEnd('.') + ". Check the internet connection. Try again goes on from here.", e);
        Log.Write("setup: the download of " + file.Name + " stopped at " + Length(packed) + " of " + file.Packed + " bytes, trying again: " + e.Message);
        token.WaitHandle.WaitOne(TimeSpan.FromSeconds(RetrySeconds));
      }
    }
  }

  static long Length(string path) {
    var info = new FileInfo(path);
    return info.Exists ? info.Length : 0;
  }

  /// Throws WebException for the network's failures only.
  void Fetch(WheelFile file, string packed, long have, long before, CancellationToken token) {
    var request = (HttpWebRequest)WebRequest.Create(Wheel);
    request.Timeout = request.ReadWriteTimeout = 30000;
    long from = file.Offset + have;
    request.AddRange(from, file.Offset + file.Packed - 1);
    using (token.Register(request.Abort))
    using (var response = (HttpWebResponse)request.GetResponse()) {
      if (response.StatusCode != HttpStatusCode.PartialContent || !(response.Headers["Content-Range"] ?? "").StartsWith("bytes " + from + "-")) {
        // Before the response is closed, which would read on.
        request.Abort();
        throw new InvalidOperationException("The server did not send the part that was asked for. A proxy or a sign-in page of the network can be the reason.");
      }
      using (Stream body = response.GetResponseStream())
      using (var output = new FileStream(packed, FileMode.Append)) {
        var buffer = new byte[1 << 16];
        while (have < file.Packed) {
          int n;
          try {
            n = body.Read(buffer, 0, (int)Math.Min(buffer.Length, file.Packed - have));
          } catch (IOException e) {
            throw new WebException(e.Message, e);
          }
          if (n == 0) throw new WebException("The connection was closed.");
          output.Write(buffer, 0, n);
          have += n;
          Interlocked.Exchange(ref done, before + have);
        }
      }
    }
  }

  void Unpack(WheelFile file, CancellationToken token) {
    string path = Path.Combine(Libraries, file.Name), packed = path + ".packed.part", part = path + ".part";
    string sha256 = null, problem = "wrong sha256";
    try {
      using (var input = new DeflateStream(File.OpenRead(packed), CompressionMode.Decompress))
      using (FileStream output = File.Create(part))
      using (SHA256 hash = SHA256.Create()) {
        var buffer = new byte[1 << 16];
        int n;
        while ((n = input.Read(buffer, 0, buffer.Length)) > 0) {
          token.ThrowIfCancellationRequested();
          hash.TransformBlock(buffer, 0, n, null, 0);
          output.Write(buffer, 0, n);
        }
        hash.TransformFinalBlock(buffer, 0, 0);
        sha256 = string.Concat(hash.Hash.Select(b => b.ToString("x2")));
      }
    } catch (InvalidDataException e) {
      problem = e.Message;
    }
    if (sha256 != file.Sha256) {
      File.Delete(part);
      File.Delete(packed);
      throw new InvalidOperationException(file.Name + " is not the file that Jetlink expects from NVIDIA (" + problem + "). It was deleted. Try again to download it again.");
    }
    File.Delete(path);
    File.Move(part, path);
    File.Delete(packed);
  }

  // An older, portable Jetlink.

  /// The data in the folder the user chose, or null: a portable folder kept it in data\jetlink.
  public static string OldData(string chosen, string folder) {
    return new[] { Path.Combine(chosen, "data", "jetlink"), Path.Combine(chosen, "jetlink"), chosen }.FirstOrDefault(d =>
      Files(d).Any() && !string.Equals(Path.GetFullPath(d).TrimEnd('\\'), Path.GetFullPath(folder).TrimEnd('\\'), StringComparison.OrdinalIgnoreCase));
  }

  /// The models and what was made from them, relative to `data`. Never the password files.
  static IEnumerable<string> Files(string data) {
    return new[] { "models", "engines" }.Where(d => Directory.Exists(Path.Combine(data, d)))
      .SelectMany(d => Directory.EnumerateFiles(Path.Combine(data, d)).Where(f => !f.EndsWith(".part")).Select(f => Path.Combine(d, Path.GetFileName(f))));
  }

  void Copy(string from, CancellationToken token) {
    Step = "Copying from the older Jetlink folder";
    Working = true;
    Log.Write("setup: copying the models from " + from);
    string[] files = Files(from).Where(f => Length(Path.Combine(folder, f)) != Length(Path.Combine(from, f))).ToArray();
    long all = files.Sum(f => Length(Path.Combine(from, f))), before = 0;
    Interlocked.Exchange(ref done, 0);
    Interlocked.Exchange(ref total, all);
    if (FreeBytes() < all) throw new IOException("There is not enough free disk space to copy " + (all / 1e9).ToString("0.0", CultureInfo.InvariantCulture) + " GB.");
    var buffer = new byte[1 << 20];
    foreach (string file in files) {
      string to = Path.Combine(folder, file);
      Directory.CreateDirectory(Path.GetDirectoryName(to));
      using (FileStream input = File.OpenRead(Path.Combine(from, file)), output = File.Create(to + ".part")) {
        int n;
        while ((n = input.Read(buffer, 0, buffer.Length)) > 0) {
          token.ThrowIfCancellationRequested();
          output.Write(buffer, 0, n);
          Interlocked.Exchange(ref done, before += n);
        }
      }
      File.Delete(to);
      File.Move(to + ".part", to);
    }
    // Last, so that a copy that broke off is not taken for a whole one.
    foreach (string name in new[] { "pick.json", "last-loaded.json" })
      if (File.Exists(Path.Combine(from, name))) File.Copy(Path.Combine(from, name), Path.Combine(folder, name), true);
    Interlocked.Exchange(ref total, 0);
    Log.Write("setup: copied " + files.Length + " files");
  }
}

/// The first start: which step, how far, and what to do when it fails.
sealed class SetupWindow : Form {
  public readonly Label Said, How;
  public readonly Button Main, Old;
  readonly ProgressBar bar;
  readonly Action cancel, tryAgain;
  bool failed;

  /// `copyOld` is null when there is a model already.
  public SetupWindow(Action cancel, Action tryAgain, Action copyOld) {
    this.cancel = cancel;
    this.tryAgain = tryAgain;
    Text = "Jetlink setup";
    // As in PasswordDialog: sizes come from the font.
    AutoScaleMode = AutoScaleMode.None;
    Font = SystemFonts.MessageBoxFont;
    int em = Font.Height, width = 28 * em;
    FormBorderStyle = FormBorderStyle.FixedDialog;
    MaximizeBox = ShowIcon = false;
    StartPosition = FormStartPosition.CenterScreen;
    AutoSize = true;
    AutoSizeMode = AutoSizeMode.GrowAndShrink;

    Said = new Label { AutoSize = true, MinimumSize = new Size(width, 0), MaximumSize = new Size(width, 0), Font = new Font(Font, FontStyle.Bold) };
    bar = new ProgressBar { Width = width, Maximum = 1000 };
    How = new Label { AutoSize = true, MinimumSize = new Size(width, 5 * em), MaximumSize = new Size(width, 0) };
    var hint = new Label { AutoSize = true, MaximumSize = new Size(width, 0), Text = "The first start downloads more than 1 GB: TensorRT from NVIDIA, under NVIDIA's license, and the driving model. "
      + "Then it prepares the model on your graphics card. That takes some minutes, only once. You can close this window, the setup goes on." };
    Main = new Button { AutoSize = true, Padding = new Padding(em / 2, 0, em / 2, 0) };
    Old = new Button { Text = "Copy from an older Jetlink folder...", AutoSize = true, Padding = Main.Padding, Visible = copyOld != null };
    Main.Click += (s, e) => (failed ? this.tryAgain : this.cancel)();
    Old.Click += (s, e) => copyOld();

    var buttons = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Anchor = AnchorStyles.Right };
    buttons.Controls.AddRange(new Control[] { Old, Main });
    var rows = new TableLayoutPanel { AutoSize = true, ColumnCount = 1, Padding = new Padding(em / 2) };
    rows.Controls.AddRange(new Control[] { Said, bar, How, hint, buttons });
    Controls.Add(rows);
  }

  public void Tell(State state, double progress) {
    failed = state.Light == Light.Red;
    Main.Text = failed ? "Try again" : "Cancel";
    Said.Text = state.Text;
    How.Text = state.Detail;
    bool known = !failed && !double.IsNaN(progress);
    bar.Style = known || failed ? ProgressBarStyle.Continuous : ProgressBarStyle.Marquee;
    bar.Value = known ? (int)(1000 * Math.Max(0, Math.Min(1, progress))) : 0;
  }
}

/// Windows' USB driver for the comma. jetlink-usb-driver.exe looks and installs,
/// and its exit code is the answer. This class decides when to look, and when to
/// offer the installation: by itself at most once in the life of this process.
/// All on the UI thread, but for the two programs.
sealed class UsbDriver {
  /// The exit codes of windows/usb-driver/main.c. Any other one is Windows' error number.
  public const int Ready = 0, NoComma = 0x4A4C0001, NoDriver = 0x4A4C0002, CannotOpen = 0x4A4C0003,
    NotAdmin = 0x4A4C0004, NoWinusbInf = 0x4A4C0005, Restart = 0x4A4C0006;
  /// No answer: the program did not run, and `error` says why.
  const int Failed = -1;

  // What the tests replace. `Look` changes nothing; `Install` shows the administrator prompt.
  public Func<int> Look, Install;
  /// Windows binds the driver by itself to a comma that has the descriptors for it. How long that may take, and how often to look.
  public double Patience = 10, Again = 2;
  /// No window by itself now: a comma is connected without USB.
  public bool Quiet;

  readonly string exe;
  readonly bool offers;
  Task<int> looking, installing;
  double lookAt, since = double.NaN;
  bool offered, asked;
  string said;
  public DriverWindow Window { get; private set; }

  /// `offers`: false in an unattended setup, which only looks.
  public UsbDriver(string exe, bool offers) {
    this.exe = exe;
    this.offers = offers;
    Look = RunLook;
    Install = RunInstall;
  }

  /// Nothing to wait for, and no window.
  public bool Idle { get { return Window == null && looking == null && installing == null && double.IsPositiveInfinity(lookAt); } }

  /// A device came or went.
  public void Changed() { lookAt = Clock.Now + Again / 2; }

  /// The menu item: shows the window whatever the answer is.
  public void Ask() {
    asked = true;
    lookAt = 0;
    if (Window != null) Window.Activate();
  }

  public void Tick() {
    int code;
    string error;
    if (Done(ref installing, out code, out error)) {
      Say("installation: " + Explain(code, error));
      if (Window != null) Window.Tell(code, code == Ready ? null : Why(code, error));
      lookAt = Clock.Now + Again;
    }
    if (installing != null) return;
    if (looking == null && Clock.Now >= lookAt) {
      lookAt = double.PositiveInfinity;
      looking = Task.Run(Look);
    }
    if (!Done(ref looking, out code, out error)) return;
    Say(Explain(code, error));
    if (code != NoDriver) since = double.NaN;
    else if (double.IsNaN(since)) since = Clock.Now;
    if (Window == null && !asked) {
      if (code != NoDriver || offered || !offers || Quiet) return;
      if (Clock.Now - since < Patience) {
        lookAt = Clock.Now + Again;
        return;
      }
    }
    if (Window == null) {
      offered = true;
      Window = new DriverWindow(() => {
        looking = null;   // its answer would be from before
        installing = Task.Run(Install);
      });
      Window.FormClosed += (s, e) => Window = null;
      Window.Show();
    }
    asked = false;
    Window.Tell(code, code == Ready || code == NoDriver || code == NoComma ? null : Why(code, error));
  }

  static bool Done(ref Task<int> task, out int code, out string error) {
    code = Failed;
    error = null;
    if (task == null || !task.IsCompleted) return false;
    if (task.IsFaulted) error = task.Exception.InnerException.Message;
    else code = task.Result;
    task = null;
    return true;
  }

  /// Each answer once in the log.
  void Say(string text) {
    if (text != said) Log.Write("USB driver: " + text);
    said = text;
  }

  static string Explain(int code, string error) {
    switch (code) {
      case Failed: return "could not run: " + error;
      case Ready: return "installed";
      case NoComma: return "no comma is connected";
      case NoDriver: return "not installed";
      default: return Why(code, error);
    }
  }

  /// What went wrong, and what to do.
  public static string Why(int code, string error) {
    const int Cancelled = 1223;
    const string ask = " If a rule of your company or its security software blocks it, ask the person who manages this computer. Do not turn security software off.";
    switch (code) {
      case Cancelled: return "The approval was not given. Nothing was changed.";
      case NotAdmin: return "The account that gave the approval has no administrator rights on this computer. Nothing was changed.";
      case NoComma: return "The comma was unplugged. Plug it in again, then try again.";
      case NoWinusbInf: return "This Windows does not have Microsoft's WinUSB driver. Install the updates of Windows, then try again.";
      case CannotOpen: return "The driver is installed, but the comma's USB link does not open. Unplug the comma and plug it in again.";
      case Restart: return "The driver is installed. Restart the computer to use it.";
      case NoDriver: return "Windows did not take the driver." + ask;
      case Failed: return "The driver's installer did not run: " + error + ask;
      default: return "Windows refused it: " + new Win32Exception(code).Message + " (error 0x" + code.ToString("X") + ")." + ask;
    }
  }

  int RunLook() {
    using (Process p = Process.Start(new ProcessStartInfo(exe) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true })) {
      Task<string> output = p.StandardOutput.ReadToEndAsync();
      if (!p.WaitForExit(30000)) {
        p.Kill();
        throw new TimeoutException("Windows did not list its USB devices in 30 seconds");
      }
      // With no problem it is the same line at every plug-in.
      if (p.ExitCode != Ready && p.ExitCode != NoComma) Log.Write("USB driver: " + output.Result.Trim());
      return p.ExitCode;
    }
  }

  /// A new process with the administrator prompt: rights that were just given
  /// are not in this one, and another account may give the approval. While the
  /// file is open like this no program of this user can change, move or delete it.
  int RunInstall() {
    using (new FileStream(exe, FileMode.Open, FileAccess.Read, FileShare.Read)) {
      try {
        using (Process p = Process.Start(new ProcessStartInfo(exe, "--install") { UseShellExecute = true, Verb = "runas" })) {
          p.WaitForExit();
          return p.ExitCode;
        }
      } catch (Win32Exception e) {
        return e.NativeErrorCode;   // 1223: No, or the prompt was closed
      }
    }
  }
}

/// Before the administrator prompt: what it is for, and time to get the rights.
/// Only a click on the button starts it, never a key that was meant for another window.
sealed class DriverWindow : Form {
  public const string Title = "Jetlink USB driver";
  public readonly Label Said, How;
  public readonly Button Main, Later;
  readonly Action install;

  public DriverWindow(Action install) {
    this.install = install;
    Text = Title;
    // As in PasswordDialog: sizes come from the font.
    AutoScaleMode = AutoScaleMode.None;
    Font = SystemFonts.MessageBoxFont;
    int em = Font.Height, width = 28 * em;
    FormBorderStyle = FormBorderStyle.FixedDialog;
    MaximizeBox = ShowIcon = false;
    StartPosition = FormStartPosition.CenterScreen;
    AutoSize = true;
    AutoSizeMode = AutoSizeMode.GrowAndShrink;
    // As in PasswordDialog: above the others when it opens, and only then.
    TopMost = true;
    Shown += (s, e) => { Activate(); TopMost = false; };

    Said = new Label { AutoSize = true, MinimumSize = new Size(width, 0), MaximumSize = new Size(width, 0), Font = new Font(Font, FontStyle.Bold) };
    How = new Label { AutoSize = true, MinimumSize = new Size(width, 6 * em), MaximumSize = new Size(width, 0) };
    Main = new Button { Text = "Install driver", AutoSize = true, Padding = new Padding(em / 2, 0, em / 2, 0) };
    Later = new Button { Text = "Later", AutoSize = true, Padding = Main.Padding };
    Main.Click += (s, e) => Begin();
    Later.Click += (s, e) => Close();
    CancelButton = Later;

    var buttons = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Anchor = AnchorStyles.Right };
    buttons.Controls.AddRange(new Control[] { Main, Later });
    var rows = new TableLayoutPanel { AutoSize = true, ColumnCount = 1, Padding = new Padding(em / 2) };
    rows.Controls.AddRange(new Control[] { Said, How, buttons });
    Controls.Add(rows);
    ActiveControl = Later;
  }

  void Begin() {
    Main.Enabled = false;
    Said.Text = "Waiting for your approval";
    How.Text = "Windows asks if jetlink-usb-driver may make changes. The prompt can be behind other windows or in the taskbar.";
    install();
  }

  /// `problem`: what went wrong, or null.
  public void Tell(int code, string problem) {
    bool gone = code == UsbDriver.NoComma;
    // A look after a failure finds what is known: the reason stays until the next try.
    if (problem == null && code == UsbDriver.NoDriver && Main.Text == "Try again" && Main.Enabled) return;
    Main.Enabled = !gone;
    bool open = code != UsbDriver.Ready && code != UsbDriver.Restart;
    Main.Visible = open;
    Main.Text = problem == null ? "Install driver" : "Try again";
    Later.Text = open ? "Later" : "Close";
    if (code == UsbDriver.Ready) {
      Said.Text = "The USB driver is installed";
      How.Text = "Jetlink can use the comma.";
    } else if (code == UsbDriver.Restart) {
      Said.Text = "Restart the computer";
      How.Text = problem;
    } else if (gone) {
      Said.Text = "The comma is not connected";
      How.Text = "Park the car. Check that Jetlink is on in the comma's settings, then plug the comma into this computer. "
        + "If the cable was in when the comma started, unplug it and plug it in again. This window goes on by itself.";
    } else if (problem != null) {
      Said.Text = "The USB driver was not installed";
      How.Text = problem;
    } else {
      Said.Text = "The USB driver for the comma is not installed";
      How.Text = "Windows has Microsoft's own driver for it. The next step sets it for the comma only, and needs the approval of an administrator."
        + Environment.NewLine + Environment.NewLine
        + "If your company uses a tool to get administrator rights, get them now, then click Install driver.";
    }
  }
}

/// Hears from Windows that a device came or went. Windows tells every top-level
/// window, also one that is never shown.
sealed class DeviceWatch : NativeWindow, IDisposable {
  readonly Action changed;
  public DeviceWatch(Action changed) {
    this.changed = changed;
    CreateHandle(new CreateParams { Caption = "Jetlink devices" });
  }
  protected override void WndProc(ref Message m) {
    const int DeviceChange = 0x219, NodesChanged = 7;
    if (m.Msg == DeviceChange && (int)m.WParam == NodesChanged) changed();
    base.WndProc(ref m);
  }
  public void Dispose() { DestroyHandle(); }
}

/// JetlinkTray.exe --usb-driver: the setup runs it when it does not start the
/// app, whose own start does the same. Looks, offers if it must, and ends.
sealed class DriverOnly : ApplicationContext {
  readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer { Interval = 250 };
  readonly DeviceWatch watch;
  public DriverOnly(UsbDriver driver) {
    watch = new DeviceWatch(driver.Changed);
    timer.Tick += (s, e) => {
      driver.Tick();
      if (driver.Idle) ExitThread();
    };
    timer.Start();
  }
  protected override void Dispose(bool disposing) {
    if (disposing) { timer.Dispose(); watch.Dispose(); }
    base.Dispose(disposing);
  }
}

static class Clock {
  static readonly Stopwatch watch = Stopwatch.StartNew();
  /// Seconds that never jump.
  public static double Now { get { return watch.Elapsed.TotalSeconds; } }
}

/// tray.log, and tray.old.log once it is full: together at most 1 MB. That is
/// over 10 hours of driving at about 70 KB an hour, so there is no age rule.
static class Log {
  /// Bytes in each of the two files.
  public static int Limit = 512 << 10;
  const int LongestText = 10000;
  public static string File;
  /// Why the last line could not be written; the menu shows it.
  public static volatile string Problem;
  static readonly object gate = new object();

  public static void Write(string text) {
    lock (gate) {
      try {
        if (text.Length > LongestText) text = text.Substring(0, LongestText) + "... (" + text.Length + " characters)";
        string line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff ", CultureInfo.InvariantCulture) + text + Environment.NewLine;
        FileInfo info = new FileInfo(File), old = new FileInfo(Path.ChangeExtension(File, ".old.log"));
        // Before 0.11.2.1 each file could be 5 MB.
        if (old.Exists && old.Length > Limit) old.Delete();
        if (info.Exists && info.Length + Encoding.UTF8.GetByteCount(line) > Limit) {
          if (info.Length > Limit) {
            byte[] all = System.IO.File.ReadAllBytes(File);
            System.IO.File.WriteAllBytes(old.FullName, all.Skip(all.Length - Limit).ToArray());
            info.Delete();
          } else {
            old.Delete();
            info.MoveTo(old.FullName);
          }
        }
        System.IO.File.AppendAllText(File, line);
        Problem = null;
      } catch (Exception e) {
        if (!(e is IOException || e is UnauthorizedAccessException)) throw;
        Problem = e.Message;
      }
    }
  }
}

/// The status page's password, to copy with a button or to select by hand.
sealed class PasswordDialog : Form {
  public readonly Label Said;

  public PasswordDialog(string password, Action<DataObject> setClipboard) {
    Text = "Jetlink status page password";
    // Windows gives this font at the screen's scale, and every size here comes from it.
    AutoScaleMode = AutoScaleMode.None;
    Font = SystemFonts.MessageBoxFont;
    int em = Font.Height;
    FormBorderStyle = FormBorderStyle.FixedDialog;
    MaximizeBox = MinimizeBox = ShowIcon = false;
    StartPosition = FormStartPosition.CenterScreen;
    AutoSize = true;
    AutoSizeMode = AutoSizeMode.GrowAndShrink;
    // The app has no window to be in front with, so start above all others.
    TopMost = true;
    Shown += (s, e) => { Activate(); TopMost = false; };

    var box = new TextBox { Text = password, ReadOnly = true, AccessibleName = "Password", Width = Math.Max(20 * em, TextRenderer.MeasureText(password, Font).Width + em) };
    Said = new Label { AutoSize = true, MinimumSize = new Size(0, 3 * em), MaximumSize = new Size(box.Width, 0) };
    var copy = new Button { Text = "Copy password", AutoSize = true, Padding = new Padding(em / 2, 0, em / 2, 0) };
    var close = new Button { Text = "Close", AutoSize = true, Padding = copy.Padding };
    copy.Click += (s, e) => Said.Text = Copy(password, setClipboard);
    close.Click += (s, e) => Close();
    AcceptButton = copy;
    CancelButton = close;

    var buttons = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Anchor = AnchorStyles.Right };
    buttons.Controls.AddRange(new Control[] { copy, close });
    var rows = new TableLayoutPanel { AutoSize = true, ColumnCount = 1, Padding = new Padding(em / 2) };
    rows.Controls.AddRange(new Control[] { box, Said, buttons });
    Controls.Add(rows);
  }

  /// Returns what to tell the user.
  public static string Copy(string password, Action<DataObject> setClipboard) {
    var data = new DataObject();
    data.SetText(password);
    // Windows' names to keep it out of the clipboard's history and cloud: a DWORD 0 each.
    foreach (string name in new[] { "ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory", "CanUploadToCloudClipboard" })
      data.SetData(name, new MemoryStream(new byte[4]));
    try {
      setClipboard(data);
      return "Copied";
    } catch (ExternalException e) {
      Log.Write("the password was not copied: " + e.Message);
      return "Could not copy, another program may be using the clipboard. Try again, or select the password and copy it by hand.";
    }
  }

  /// Stays after the app ends. Tries for half a second while another program has the clipboard.
  public static void SetClipboard(DataObject data) { Clipboard.SetDataObject(data, true, 5, 100); }
}

sealed class TrayApp : ApplicationContext {
  const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run", OwnKey = @"Software\JetlinkTray";
  const int Port = 5600;
  const string QuitEvent = @"Local\JetlinkTray.Quit";
  const string DriverName = "jetlink-usb-driver.exe";

  readonly string folder;
  readonly Setup setup;
  readonly Supervisor supervisor;
  readonly EventWaitHandle quit;
  readonly NotifyIcon icon = new NotifyIcon();
  readonly Dictionary<Light, Icon> icons = new Dictionary<Light, Icon>();
  readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer { Interval = 500 };
  readonly ToolStripMenuItem line = new ToolStripMenuItem { Enabled = false }, modelLine = new ToolStripMenuItem { Enabled = false, Visible = false };
  readonly ToolStripMenuItem startStop, autostart, keepAwake;
  bool awake, warnedBattery, settingUp, failed;
  string shown, shownModel, tickProblem;
  PasswordDialog dialog;
  SetupWindow window;
  readonly UsbDriver driver;
  readonly DeviceWatch watch;

  [STAThread]
  static int Main(string[] args) {
    if (args.Length == 1 && args[0] == "--quit") return AskToQuit();
    if (args.Length == 1 && args[0] == "--usb-driver") return OnlyDriver();
    bool first;
    using (var one = new Mutex(true, @"Local\JetlinkTray", out first)) {
      if (!first) {
        MessageBox.Show("Jetlink is already running. Its icon is in the taskbar's corner.", "Jetlink");
        return 1;
      }
      try {
        Native.SetProcessDPIAware();
        Application.EnableVisualStyles();
        string folder = Path.GetDirectoryName(LogFile);
        Directory.CreateDirectory(folder);
        Log.File = LogFile;
        Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
        Application.ThreadException += (s, e) => {
          Log.Write("error: " + e.Exception);
          MessageBox.Show(e.Exception.Message, "Jetlink", MessageBoxButtons.OK, MessageBoxIcon.Error);
        };
        Log.Write("Jetlink tray started");
        using (var quit = new EventWaitHandle(false, EventResetMode.AutoReset, QuitEvent))
        using (var app = new TrayApp(folder, quit, !args.Contains("--no-offer"))) {
          try { Application.Run(app); } finally { app.End(); }
        }
        Log.Write("Jetlink tray ended");
        return 0;
      } catch (Exception e) {
        if (Log.File != null) Log.Write("fatal: " + e);
        MessageBox.Show(e.Message, "Jetlink", MessageBoxButtons.OK, MessageBoxIcon.Error);
        return 1;
      }
    }
  }

  /// All of Jetlink's data is beside the log, the server's too.
  static string LogFile { get { return Path.Combine(Environment.GetEnvironmentVariable("LOCALAPPDATA"), "Jetlink", "tray.log"); } }

  /// --quit: the running app of this login stops its server and ends. 0 when none runs any more, 1 after 15 s.
  static int AskToQuit() {
    var self = Process.GetCurrentProcess();
    double end = Clock.Now + 15;
    while (true) {
      Process[] others = Process.GetProcessesByName(self.ProcessName).Where(p => p.Id != self.Id && p.SessionId == self.SessionId).ToArray();
      if (others.Length == 0) return 0;
      string problem = "it did not end in 15 s";
      try {
        EventWaitHandle quit;
        if (EventWaitHandle.TryOpenExisting(QuitEvent, out quit)) using (quit) quit.Set();
        // One that only says "already running" ends with its message.
        foreach (Process other in others) other.CloseMainWindow();
      } catch (Exception e) {
        problem = e.Message;
      }
      if (Clock.Now > end) {
        Log.File = LogFile;
        Log.Write("--quit: Jetlink still runs: " + problem);
        return 1;
      }
      Thread.Sleep(200);
    }
  }

  static int OnlyDriver() {
    try {
      Native.SetProcessDPIAware();
      Application.EnableVisualStyles();
      Directory.CreateDirectory(Path.GetDirectoryName(LogFile));
      Log.File = LogFile;
      using (var context = new DriverOnly(new UsbDriver(DriverExe, true))) Application.Run(context);
      return 0;
    } catch (Exception e) {
      if (Log.File != null) Log.Write("--usb-driver: " + e);
      MessageBox.Show(e.Message, "Jetlink", MessageBoxButtons.OK, MessageBoxIcon.Error);
      return 1;
    }
  }

  static string DriverExe { get { return Path.Combine(Path.GetDirectoryName(Application.ExecutablePath), DriverName); } }

  /// `offers`: may it open the window for the USB driver by itself?
  TrayApp(string folder, EventWaitHandle quit, bool offers) {
    this.folder = folder;
    this.quit = quit;
    string bin = Path.GetDirectoryName(Application.ExecutablePath);
    setup = new Setup(folder, Path.Combine(Path.GetDirectoryName(bin), "lib", "tensorrt"));
    supervisor = new Supervisor(Path.Combine(bin, Supervisor.ServerName), folder, Port, Balloon, setup);
    foreach (Light light in Enum.GetValues(typeof(Light))) icons[light] = Draw(light);
    driver = new UsbDriver(DriverExe, offers);
    watch = new DeviceWatch(driver.Changed);

    startStop = new ToolStripMenuItem("Stop", null, (s, e) => { if (supervisor.Wanted) supervisor.Stop(); else supervisor.Start(); });
    autostart = new ToolStripMenuItem("Start with Windows", null, (s, e) => SetAutostart(!autostart.Checked)) { Checked = Autostart };
    keepAwake = new ToolStripMenuItem("Keep awake while a comma is connected", null, (s, e) => {
      Registry.SetValue(@"HKEY_CURRENT_USER\" + OwnKey, "KeepAwake", keepAwake.Checked ? 0 : 1);
      keepAwake.Checked = !keepAwake.Checked;
    }) { Checked = !0.Equals(Registry.GetValue(@"HKEY_CURRENT_USER\" + OwnKey, "KeepAwake", 1)) };
    icon.ContextMenuStrip = new ContextMenuStrip();
    icon.ContextMenuStrip.Items.AddRange(new ToolStripItem[] {
      line, modelLine, new ToolStripSeparator(), startStop,
      new ToolStripMenuItem("Open status page", null, (s, e) => Shell("http://127.0.0.1:" + Port + "/")),
      new ToolStripMenuItem("Show status page password", null, (s, e) => ShowPassword()),
      new ToolStripMenuItem("Open log", null, (s, e) => Shell(Log.File)),
      new ToolStripMenuItem("Install USB driver...", null, (s, e) => driver.Ask()),
      new ToolStripSeparator(), autostart, keepAwake, new ToolStripSeparator(),
      new ToolStripMenuItem("Quit", null, (s, e) => ExitThread()),
    });

    SystemEvents.SessionEnded += SessionEnded;
    supervisor.Start();
    timer.Tick += (s, e) => Tick();
    Tick();
    icon.Visible = true;
    WarnLid();
    timer.Start();
  }

  void ShowPassword() {
    string password = supervisor.PagePassword();
    // Never two, and never an old one: the password can change.
    if (dialog != null) dialog.Close();
    dialog = new PasswordDialog(password, PasswordDialog.SetClipboard);
    dialog.Show();
  }

  void SessionEnded(object sender, SessionEndedEventArgs e) { ExitThread(); }

  void End() {
    timer.Stop();
    SystemEvents.SessionEnded -= SessionEnded;
    icon.Visible = false;
    supervisor.StopAndWait();
    watch.Dispose();
    icon.Dispose();
  }

  /// Shows the window when the setup begins and when it fails; the user may close it in between.
  void ShowSetup(State state) {
    bool begun = supervisor.SettingUp && !settingUp, ended = !supervisor.SettingUp && settingUp;
    bool fails = supervisor.SettingUp && state.Light == Light.Red;
    if (window == null && (begun || fails && !failed)) {
      window = new SetupWindow(supervisor.Stop, () => supervisor.TryAgain(), setup.NeedsModel() ? CopyOld : (Action)null);
      window.FormClosed += (s, e) => window = null;
      window.Show();
    }
    settingUp = supervisor.SettingUp;
    failed = fails;
    if (window != null) window.Tell(state, supervisor.Progress);
    if (!ended) return;
    if (window != null) window.Close();
    if (supervisor.Wanted) icon.ShowBalloonTip(10000, "Jetlink", "Jetlink is ready. Plug in the comma.", ToolTipIcon.Info);
  }

  void CopyOld() {
    using (var picker = new FolderBrowserDialog { Description = "Choose the older Jetlink folder. Its models are copied. The older folder stays as it is.", ShowNewFolderButton = false }) {
      if (picker.ShowDialog(window) != DialogResult.OK) return;
      string source = Setup.OldData(picker.SelectedPath, folder);
      if (source != null) supervisor.TryAgain(source);
      else MessageBox.Show("There are no Jetlink models in " + picker.SelectedPath + ".", "Jetlink");
    }
  }

  void Tick() {
    if (quit.WaitOne(0)) {
      Log.Write("asked to quit");
      ExitThread();
      return;
    }
    State state;
    string model = null;
    try {
      supervisor.Tick();
      state = supervisor.State();
      model = supervisor.Model();
      KeepAwake(keepAwake.Checked && supervisor.CommaConnected);
      if (!warnedBattery && SystemInformation.PowerStatus.PowerLineStatus == PowerLineStatus.Offline) {
        warnedBattery = true;
        Log.Write("on battery");
        Balloon("This computer runs on battery. Connect its charger before you drive.");
      }
      tickProblem = null;
    } catch (Exception e) {
      if (tickProblem != e.Message) Log.Write("error: " + e);
      tickProblem = e.Message;
      state = new State(Light.Red, "Jetlink error", e.Message);
    }
    if (shown != state.Text) Log.Write("state: " + state.Light + ", " + state.Line);
    shown = state.Text;
    if (model != null && model != shownModel) Log.Write("loaded: " + model);
    shownModel = model ?? shownModel;
    modelLine.Visible = model != null;
    modelLine.Text = ("Loaded: " + model).Replace("&", "&&");
    icon.Icon = icons[state.Light];
    icon.Text = state.Tooltip;
    line.Text = (state.Line + (Log.Problem == null ? "" : ". The log cannot be written: " + Log.Problem)).Replace("&", "&&");
    startStop.Text = supervisor.Wanted ? "Stop" : "Start";
    ShowSetup(state);
    driver.Quiet = supervisor.OnNetwork;
    driver.Tick();
  }

  void Balloon(string text) { icon.ShowBalloonTip(10000, "Jetlink", text, ToolTipIcon.Warning); }

  static void Shell(string target) { using (Process.Start(new ProcessStartInfo(target) { UseShellExecute = true })) { } }

  static string OwnCommand { get { return "\"" + Application.ExecutablePath + "\""; } }
  static bool Autostart {
    get { using (RegistryKey key = Registry.CurrentUser.OpenSubKey(RunKey)) return key != null && OwnCommand.Equals(key.GetValue("JetlinkTray")); }
  }
  void SetAutostart(bool on) {
    using (RegistryKey key = Registry.CurrentUser.CreateSubKey(RunKey)) {
      if (on) key.SetValue("JetlinkTray", OwnCommand); else key.DeleteValue("JetlinkTray", false);
    }
    autostart.Checked = on;
  }

  /// Windows keeps the request for this thread, so it is only sent on a change.
  void KeepAwake(bool on) {
    if (on == awake) return;
    const uint Continuous = 0x80000000, SystemRequired = 1;
    if (Native.SetThreadExecutionState(Continuous | (on ? SystemRequired : 0)) == 0) throw new InvalidOperationException("Windows refused the keep-awake request");
    awake = on;
    Log.Write(on ? "keeping the computer awake" : "the computer may sleep");
  }

  void WarnLid() {
    int? action = Native.LidAction();
    Log.Write("lid: " + (action == null ? "none, or its setting cannot be read" : action == 0 ? "closing does nothing" : "closing stops the server"));
    if (action > 0) Balloon("Closing the lid stops this computer, and the big model with it. Leave the lid open, or set the lid to do nothing in Windows.");
  }

  static Icon Draw(Light light) {
    Color color = light == Light.Green ? Color.LimeGreen : light == Light.Yellow ? Color.Gold : light == Light.Red ? Color.Red : Color.Gray;
    Size size = SystemInformation.SmallIconSize;
    using (var bitmap = new Bitmap(size.Width, size.Height))
    using (Graphics g = Graphics.FromImage(bitmap))
    using (var brush = new SolidBrush(color)) {
      g.SmoothingMode = SmoothingMode.AntiAlias;
      g.FillEllipse(brush, 1, 1, size.Width - 3, size.Height - 3);
      g.DrawEllipse(Pens.Black, 1, 1, size.Width - 3, size.Height - 3);
      return Icon.FromHandle(bitmap.GetHicon());
    }
  }
}

static class Native {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);
  [DllImport("kernel32.dll", SetLastError = true)] public static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateJobObject(IntPtr security, string name);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr job, int kind, ref ExtendedLimits limits, int size);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool AttachConsole(int process);
  [DllImport("kernel32.dll")] static extern bool FreeConsole();
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetConsoleCtrlHandler(IntPtr handler, bool add);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool GenerateConsoleCtrlEvent(uint kind, uint group);
  [DllImport("powrprof.dll")] static extern bool GetPwrCapabilities([Out] byte[] capabilities);
  [DllImport("powrprof.dll")] static extern uint PowerGetActiveScheme(IntPtr root, out IntPtr scheme);
  [DllImport("powrprof.dll")] static extern uint PowerReadACValueIndex(IntPtr root, IntPtr scheme, ref Guid group, ref Guid setting, out uint value);
  [DllImport("powrprof.dll")] static extern uint PowerReadDCValueIndex(IntPtr root, IntPtr scheme, ref Guid group, ref Guid setting, out uint value);
  [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr memory);

  /// JOBOBJECT_EXTENDED_LIMIT_INFORMATION.
  [StructLayout(LayoutKind.Sequential)]
  struct ExtendedLimits {
    public long ProcessTime, JobTime;
    public uint Flags;
    public UIntPtr MinimumSet, MaximumSet;
    public uint ActiveProcesses;
    public UIntPtr Affinity;
    public uint Priority, Scheduling;
    public ulong Reads, Writes, Others, ReadBytes, WriteBytes, OtherBytes;
    public UIntPtr ProcessMemory, JobMemory, PeakProcess, PeakJob;
  }

  /// A job whose processes Windows ends when this process ends, however it
  /// ends: the handle is never closed here.
  public static IntPtr KillOnCloseJob() {
    IntPtr job = CreateJobObject(IntPtr.Zero, null);
    var limits = new ExtendedLimits { Flags = 0x2000 };
    if (job == IntPtr.Zero || !SetInformationJobObject(job, 9, ref limits, Marshal.SizeOf(limits))) throw new Win32Exception();
    return job;
  }

  /// Ctrl+C in the server's own hidden console: Windows has no SIGTERM. This
  /// process joins that console for the moment, so it ignores the event itself.
  public static bool CtrlC(int process) {
    FreeConsole();
    if (!AttachConsole(process)) return false;
    bool sent = SetConsoleCtrlHandler(IntPtr.Zero, true) && GenerateConsoleCtrlEvent(0, 0);
    int error = Marshal.GetLastWin32Error();
    FreeConsole();
    if (!sent) Log.Write("Ctrl+C: " + new Win32Exception(error).Message);
    return sent;
  }

  /// Undoes the ignoring, which a new process would inherit.
  public static void HearCtrlC() {
    if (!SetConsoleCtrlHandler(IntPtr.Zero, false)) throw new Win32Exception();
  }

  /// What closing the lid does on the power source in use, 0 for nothing;
  /// null with no lid or when Windows does not say.
  public static int? LidAction() {
    var capabilities = new byte[76];
    if (!GetPwrCapabilities(capabilities) || capabilities[2] == 0) return null;
    var buttons = new Guid("4f971e89-eebd-4455-a8de-9e59040e7347");
    var lid = new Guid("5ca83367-6e45-459f-a27b-476b1d01c936");
    IntPtr scheme;
    uint value;
    if (PowerGetActiveScheme(IntPtr.Zero, out scheme) != 0) return null;
    uint error = SystemInformation.PowerStatus.PowerLineStatus == PowerLineStatus.Offline
      ? PowerReadDCValueIndex(IntPtr.Zero, scheme, ref buttons, ref lid, out value)
      : PowerReadACValueIndex(IntPtr.Zero, scheme, ref buttons, ref lid, out value);
    LocalFree(scheme);
    return error == 0 ? (int?)value : null;
  }
}
