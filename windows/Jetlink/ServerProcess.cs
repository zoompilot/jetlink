using System.ComponentModel;
using System.Diagnostics;
using System.Text;

namespace Jetlink;

/// <summary>Runs `jetlink-server app`: keeps the window it last described, sends
/// it a button's words, and starts it again when it dies. Use it from one
/// thread, which its events come back on.</summary>
public sealed class ServerProcess
{
  private readonly string file, arguments;
  private readonly StreamWriter log;
  private StreamWriter? input;
  private TaskCompletionSource stop = new();
  private Task run = Task.CompletedTask;

  public ServerProcess(string file, string arguments, string logFile)
  {
    (this.file, this.arguments) = (file, arguments);
    Directory.CreateDirectory(Path.GetDirectoryName(logFile)!);
    if (File.Exists(logFile) && new FileInfo(logFile).Length > 5_000_000) File.Move(logFile, logFile + ".old", overwrite: true);
    log = new(new FileStream(logFile, FileMode.Append, FileAccess.Write, FileShare.ReadWrite)) { AutoFlush = true };
  }

  public WindowState State { get; private set; } = WindowState.Stopped;
  public bool Running { get; private set; }
  /// <summary>The log's last lines.</summary>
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
    stop.TrySetResult();
    return run;
  }

  public void Send(string words)
  {
    try
    {
      input?.Write(words + "\n");
    }
    catch (IOException) { }  // it died, and Run is about to know
  }

  /// <summary>Shows a window with no server behind it: a demo's.</summary>
  public void Show(WindowState state, bool running)
  {
    (State, Running) = (state, running);
    Changed?.Invoke();
  }

  public void Log(string line)
  {
    line = $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} {line}";
    log.WriteLine(line);
    Lines.Enqueue(line);
    if (Lines.Count > 1000) Lines.Dequeue();
    Logged?.Invoke();
  }

  private async Task Run()
  {
    stop = new();
    Show(State, running: true);
    while (true)
    {
      var code = await Serve();
      // 1: it cannot serve on this PC, and its last window says why.
      if (stop.Task.IsCompleted || code == 1) break;
      Log($"The server ended with code {code}.");
      Show(WindowState.Stopped with { Summary = new("Restarting…", "info"), Detail = $"The server ended with code {code}. It starts again in 5 seconds." }, running: true);
      await Task.WhenAny(stop.Task, Task.Delay(5000));
      if (stop.Task.IsCompleted) break;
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
}
