using System.Collections.Concurrent;
using System.IO.Pipes;
using System.Runtime.Versioning;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Json;
using System.Threading.Channels;

namespace Jetlink;

/// <summary>A line from the service to a window: what to show, or more of the log.</summary>
public sealed record Message(WindowState? Window = null, bool Running = false, string[]? Log = null)
{
  /// <summary>What a window sends besides a button's words.</summary>
  public const string Start = "server-start", Stop = "server-stop";
}

/// <summary>Runs the server with no window, and tells each window that connects
/// to its named pipe what to show. A window sends a button's words back, or
/// Message.Start or Stop. Use it from one thread, as ServerProcess: OneThread.Run.</summary>
[SupportedOSPlatform("windows")]
public sealed class ServiceHost(ServerProcess server, string pipe)
{
  public const string Pipe = "Jetlink", Account = @"NT SERVICE\Jetlink";

  private readonly List<(Stream Pipe, ChannelWriter<Message> News)> windows = [];

  /// <summary>Ends when `stop` is asked for and the server has ended.</summary>
  public async Task Run(CancellationToken stop)
  {
    server.Changed += () => Tell(Now);
    server.Logged += () => Tell(new(Log: [server.Lines.Last()]));
    server.Start();
    for (var first = true; !stop.IsCancellationRequested;)
    {
      try
      {
        var stream = Listen(first);
        first = false;
        try
        {
          await stream.WaitForConnectionAsync(stop);
        }
        catch
        {
          stream.Dispose();
          throw;
        }
        _ = Serve(stream);
      }
      catch (OperationCanceledException) { }
      catch (Exception error) when (error is IOException or UnauthorizedAccessException)
      {
        // The comma is served all the same.
        server.Log($"Jetlink's window cannot connect: {error.Message}");
        await Task.WhenAny(Task.Delay(30_000, stop));
      }
    }
    await server.Stop();
    foreach (var window in windows) window.Pipe.Dispose();
  }

  private Message Now => new(server.State, server.Running);

  private void Tell(Message message)
  {
    foreach (var window in windows) window.News.TryWrite(message);
  }

  /// <summary>Any user of this PC may connect, and nobody over the network.</summary>
  private NamedPipeServerStream Listen(bool first)
  {
    var access = new PipeSecurity();
    access.AddAccessRule(new(new SecurityIdentifier(WellKnownSidType.NetworkSid, null), PipeAccessRights.FullControl, AccessControlType.Deny));
    access.AddAccessRule(new(new SecurityIdentifier(WellKnownSidType.AuthenticatedUserSid, null), PipeAccessRights.ReadWrite, AccessControlType.Allow));
    access.AddAccessRule(new(WindowsIdentity.GetCurrent().User!, PipeAccessRights.FullControl, AccessControlType.Allow));
    // First: refused when another program has taken the name.
    var options = PipeOptions.Asynchronous | (first ? PipeOptions.FirstPipeInstance : 0);
    return NamedPipeServerStreamAcl.Create(
      pipe, PipeDirection.InOut, NamedPipeServerStream.MaxAllowedServerInstances, PipeTransmissionMode.Byte, options, 0, 0, access);
  }

  private async Task Serve(NamedPipeServerStream stream)
  {
    // A window that hangs loses the oldest news and holds nobody up.
    var news = Channel.CreateBounded<Message>(new BoundedChannelOptions(1000) { FullMode = BoundedChannelFullMode.DropOldest });
    news.Writer.TryWrite(new(server.State, server.Running, [.. server.Lines]));
    windows.Add((stream, news.Writer));
    var writing = Write();
    try
    {
      using var reader = new StreamReader(stream, leaveOpen: true);
      while (await reader.ReadLineAsync() is { } words) Do(words);
    }
    catch (Exception error) when (error is IOException or ObjectDisposedException) { }  // the window went
    windows.Remove((stream, news.Writer));
    news.Writer.Complete();
    stream.Dispose();
    await writing;

    async Task Write()
    {
      try
      {
        await foreach (var message in news.Reader.ReadAllAsync())
        {
          var line = JsonSerializer.SerializeToUtf8Bytes(message, WindowState.Json);
          await stream.WriteAsync((byte[])[.. line, (byte)'\n']);
        }
      }
      catch (Exception error) when (error is IOException or ObjectDisposedException or InvalidOperationException) { }
    }
  }

  private void Do(string words)
  {
    const string import = "import ";
    if (words == Message.Start) server.Start();
    else if (words == Message.Stop) _ = server.Stop();
    // Another computer's file would be asked for in this PC's name.
    else if (words.StartsWith(import) && (words[import.Length..] is var path) && !(path.Length > 2 && char.IsAsciiLetter(path[0]) && path[1] == ':'))
      server.Log($"Not adding {path}: copy it to this PC first.");
    else server.Send(words);
  }
}

/// <summary>Runs async code on the calling thread alone, as a window's thread does.</summary>
public sealed class OneThread : SynchronizationContext
{
  private readonly BlockingCollection<(SendOrPostCallback Call, object? State)> calls = [];

  public override void Post(SendOrPostCallback call, object? state)
  {
    try
    {
      calls.Add((call, state));
    }
    catch (InvalidOperationException) { }  // Run has ended
  }

  /// <summary>Returns when `main` has ended.</summary>
  public void Run(Func<Task> main)
  {
    SetSynchronizationContext(this);
    var task = main();
    task.ContinueWith(_ => calls.CompleteAdding(), TaskScheduler.Default);
    foreach (var (call, state) in calls.GetConsumingEnumerable()) call(state);
    task.GetAwaiter().GetResult();
  }
}
