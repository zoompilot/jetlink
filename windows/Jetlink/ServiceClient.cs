using System.IO.Pipes;
using System.Runtime.Versioning;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Json;

namespace Jetlink;

/// <summary>The service's server, over its named pipe (ServiceHost). Connects
/// again when the service comes back.</summary>
public sealed class ServiceClient(string pipe) : IServer
{
  private static readonly WindowState unreachable = WindowState.Stopped with
  {
    Summary = new("Service not running", "bad"),
    Detail = "Jetlink's service starts with the PC. If this stays, restart the PC or run Jetlink's installer again.",
  };

  private readonly CancellationTokenSource closed = new();
  private NamedPipeClientStream? stream;
  private Task? run;

  public WindowState State { get; private set; } = WindowState.Stopped;
  public bool Running { get; private set; }
  public Queue<string> Lines { get; } = new();

  public event Action? Changed;
  public event Action? Logged;

  public void Start()
  {
    if (run == null) run = Run();
    else Send(Message.Start);
  }

  public Task Stop()
  {
    Send(Message.Stop);
    return Task.CompletedTask;
  }

  public async void Send(string words)
  {
    try
    {
      if (stream is { IsConnected: true }) await stream.WriteAsync(Encoding.UTF8.GetBytes(words + "\n"));
    }
    catch (Exception error) when (error is IOException or ObjectDisposedException or InvalidOperationException) { }  // Run is about to know
  }

  /// <summary>Lets the service read the file first: its account sees nothing in
  /// a user's folders.</summary>
  [SupportedOSPlatform("windows")]
  public void Import(string path)
  {
    try
    {
      var file = new FileInfo(path);
      var access = file.GetAccessControl(AccessControlSections.Access);
      access.AddAccessRule(new(ServiceHost.Account, FileSystemRights.Read, AccessControlType.Allow));
      file.SetAccessControl(access);
    }
    catch (Exception error) when (error is IOException or UnauthorizedAccessException or IdentityNotMappedException or NotSupportedException or InvalidOperationException) { }  // the server says so if it cannot read it
    Send($"import {path}");
  }

  public Task Close()
  {
    closed.Cancel();
    return run ?? Task.CompletedTask;
  }

  private async Task Run()
  {
    while (!closed.IsCancellationRequested)
    {
      try
      {
        using var link = new NamedPipeClientStream(".", pipe, PipeDirection.InOut, PipeOptions.Asynchronous);
        await link.ConnectAsync(100, closed.Token);
        stream = link;
        Lines.Clear();
        using var reader = new StreamReader(link);
        while (await reader.ReadLineAsync(closed.Token) is { } line) Take(JsonSerializer.Deserialize<Message>(line, WindowState.Json)!);
      }
      catch (OperationCanceledException) { break; }
      catch (Exception error) when (error is IOException or TimeoutException or UnauthorizedAccessException or JsonException) { }
      stream = null;
      (State, Running) = (unreachable, false);
      Changed?.Invoke();
      await Task.WhenAny(Task.Delay(1000, closed.Token));
    }
  }

  private void Take(Message message)
  {
    if (message.Window != null)
    {
      (State, Running) = (message.Window, message.Running);
      Changed?.Invoke();
    }
    if (message.Log is not { Length: > 0 } log) return;
    foreach (var line in log) Lines.Enqueue(line);
    while (Lines.Count > 1000) Lines.Dequeue();
    Logged?.Invoke();
  }
}
