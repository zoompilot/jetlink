namespace Jetlink;

/// <summary>The server as the window sees it: its own (ServerProcess) or the
/// service's (ServiceClient). Events come back on the thread that started it.</summary>
public interface IServer
{
  WindowState State { get; }
  bool Running { get; }
  /// <summary>The log's last lines.</summary>
  Queue<string> Lines { get; }

  event Action? Changed;
  event Action? Logged;

  void Start();
  Task Stop();
  /// <summary>Sends a button's words.</summary>
  void Send(string words);
  /// <summary>Adds a model file.</summary>
  void Import(string path);
  /// <summary>The app is quitting: its own server ends with it, the service's does not.</summary>
  Task Close();
}
