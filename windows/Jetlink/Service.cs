using System.ServiceProcess;
using Microsoft.Win32;

namespace Jetlink;

/// <summary>The Windows service: the server from when the PC starts, with
/// nobody signed in. It runs as NT SERVICE\Jetlink, an account of its own that
/// can change nothing but its data.</summary>
public sealed class Service : ServiceBase
{
  private const string Key = @"HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\Jetlink";

  public static readonly string Data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "Jetlink");
  public static readonly bool Installed = Registry.GetValue(Key, "ImagePath", null) != null;

  private readonly CancellationTokenSource stop = new();
  private readonly OneThread loop = new();
  private ServerProcess? server;
  private Thread? thread;

  public Service() => (ServiceName, CanShutdown, CanHandlePowerEvent) = ("Jetlink", true, true);

  protected override void OnStart(string[] args)
  {
    server = ServerProcess.Installed($" --cache \"{Data}\"", Data, keepTrying: true);
    var host = new ServiceHost(server, ServiceHost.Pipe);
    // What it does not catch ends the process, and Windows starts the service again.
    thread = new(() => loop.Run(() => host.Run(stop.Token)));
    thread.Start();
  }

  protected override void OnStop()
  {
    RequestAdditionalTime(TimeSpan.FromSeconds(20));  // ServerProcess gives the server ten
    stop.Cancel();
    thread?.Join();
  }

  protected override void OnShutdown() => OnStop();

  protected override bool OnPowerEvent(PowerBroadcastStatus status)
  {
    // From sleep or Fast Startup's hibernation, which its GPU state may not have survived.
    if (status == PowerBroadcastStatus.ResumeAutomatic)
    {
      loop.Post(_ =>
      {
        server!.Log("The PC woke up. The server starts again.");
        server.Restart();
      }, null);
    }
    return true;
  }
}
