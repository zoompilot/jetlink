namespace Jetlink;

/// <summary>A window with no server behind it: `--demo`'s.</summary>
public sealed class DemoServer(WindowState state) : IServer
{
  public WindowState State => state;
  public bool Running => state.Engine != null;
  public Queue<string> Lines { get; } = new();

  public event Action? Changed;
  public event Action? Logged { add { } remove { } }

  public void Start() => Changed?.Invoke();
  public Task Stop() => Task.CompletedTask;
  public void Send(string words) { }
  public void Import(string path) { }
  public Task Close() => Task.CompletedTask;
}
