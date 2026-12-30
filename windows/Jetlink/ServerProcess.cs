using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

namespace Jetlink;

/// <summary>Runs `jetlink-server app`: keeps the window it last described, sends
/// it a button's words, and starts it again when it dies. Use it from one
/// thread, which its events come back on.</summary>
public sealed class ServerProcess : IServer
{
  private readonly string file, arguments, logFile;
  private readonly bool keepTrying;
  private StreamWriter log;
  private long maxLog = 5_000_000;
  private bool again;
  private StreamWriter? input;
  private TaskCompletionSource stop = new();
  private Task run = Task.CompletedTask;

  /// <summary>`keepTrying` starts a server again that says it cannot serve on
  /// this PC: as the PC starts, the graphics driver may not be ready yet.</summary>
  public ServerProcess(string file, string arguments, string logFile, bool keepTrying = false)
  {
    (this.file, this.arguments, this.logFile, this.keepTrying) = (file, arguments, logFile, keepTrying);
    Directory.CreateDirectory(Path.GetDirectoryName(logFile)!);
    log = OpenLog();
  }

  /// <summary>The log of the server whose files are in `data`.</summary>
  public static string LogIn(string data) => Path.Combine(data, "logs", "jetlink.log");

  /// <summary>The server in the app's folder.</summary>
  public static ServerProcess Installed(string arguments, string data, bool keepTrying = false)
  {
    var server = Path.Combine(AppContext.BaseDirectory, "server");
    return new(
      Path.Combine(server, "bin", "jetlink-server.exe"), $"app --tensorrt-libs \"{Path.Combine(server, "lib", "tensorrt_libs")}\"{arguments}", LogIn(data), keepTrying);
  }

  private StreamWriter OpenLog()
  {
    try
    {
      if (File.Exists(logFile) && new FileInfo(logFile).Length > maxLog) File.Move(logFile, logFile + ".old", overwrite: true);
    }
    catch (IOException)
    {
      maxLog += 1_000_000;  // another program is reading it: try again later
    }
    return new(new FileStream(logFile, FileMode.Append, FileAccess.Write, FileShare.ReadWrite)) { AutoFlush = true };
  }

  public WindowState State { get; private set; } = WindowState.Stopped;
  public bool Running { get; private set; }
  public Queue<string> Lines { get; } = new();

  public event Action? Changed;
  public event Action? Logged;

  public void Start()
  {
    if (!Running) run = Run();
  }

  /// <summary>Ends when the server has.</summary>
  public Task Stop()
  {
    again = false;
    stop.TrySetResult();
    return run;
  }

  /// <summary>Ends the server that runs, and starts another.</summary>
  public void Restart()
  {
    if (!Running || stop.Task.IsCompleted) return;
    again = true;
    stop.TrySetResult();
  }

  public Task Close() => Stop();

  public void Import(string path) => Send($"import {path}");

  public void Send(string words)
  {
    try
    {
      input?.Write(words + "\n");
    }
    catch (IOException) { }  // it died, and Run is about to know
  }

  private void Show(WindowState state, bool running)
  {
    (State, Running) = (state, running);
    // For as long as this thread lives, or until told otherwise.
    SetThreadExecutionState(state.KeepAwake ? 0x80000001 : 0x80000000);  // ES_CONTINUOUS, with ES_SYSTEM_REQUIRED
    Changed?.Invoke();
  }

  public void Log(string line)
  {
    line = $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} {line}";
    log.WriteLine(line);
    if (log.BaseStream.Length > maxLog)
    {
      log.Dispose();
      log = OpenLog();
    }
    Lines.Enqueue(line);
    if (Lines.Count > 1000) Lines.Dequeue();
    Logged?.Invoke();
  }

  private async Task Run()
  {
    stop = new();
    Show(State, running: true);
    for (var wait = 5; ;)
    {
      var code = await Serve();
      if (!stop.Task.IsCompleted)
      {
        // 1: it cannot serve on this PC, and its last window says why.
        if (code == 1 && !keepTrying) break;
        if (code == 1) Log($"The server cannot serve yet. It tries again in {wait} seconds.");
        else
        {
          wait = 5;
          Log($"The server ended with code {code}.");
          Show(WindowState.Stopped with { Summary = new("Restarting…", "info"), Detail = $"The server ended with code {code}. It starts again in 5 seconds." }, running: true);
        }
        await Task.WhenAny(stop.Task, Task.Delay(wait * 1000));
        if (code == 1) wait = Math.Min(wait * 2, 300);
      }
      if (!stop.Task.IsCompleted) continue;
      if (!again) break;
      (again, stop, wait) = (false, new(), 5);
    }
    Show(stop.Task.IsCompleted ? WindowState.Stopped : State, running: false);
  }

  /// <summary>One run of the server, to its exit code.</summary>
  private async Task<int> Serve()
  {
    var utf8 = new UTF8Encoding(false);
    using var server = new Process
    {
      StartInfo = new(file, arguments)
      {
        CreateNoWindow = true,
        RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
        StandardInputEncoding = utf8, StandardOutputEncoding = utf8, StandardErrorEncoding = utf8,
      },
    };
    try
    {
      server.Start();
    }
    catch (Win32Exception error)
    {
      State = WindowState.Stopped with { Summary = new("Failed", "bad"), Detail = $"{file}: {error.Message}" };
      return 1;
    }
    var pipe = input = server.StandardInput;
    pipe.AutoFlush = true;
    var ended = Task.WhenAll(ReadWindows(server.StandardOutput), ReadLog(server.StandardError), server.WaitForExitAsync());
    if (await Task.WhenAny(ended, stop.Task) == stop.Task)
    {
      // The end of its input is how it is told to stop.
      input = null;
      pipe.Close();
      if (await Task.WhenAny(ended, Task.Delay(10_000)) != ended) server.Kill();
    }
    input = null;
    await ended;
    return server.ExitCode;
  }

  private async Task ReadWindows(StreamReader output)
  {
    while (await output.ReadLineAsync() is { } line) Show(WindowState.Parse(line), running: true);
  }

  private async Task ReadLog(StreamReader errors)
  {
    while (await errors.ReadLineAsync() is { } line) Log(line);
  }

  [DllImport("kernel32.dll")]
  private static extern uint SetThreadExecutionState(uint flags);
}
