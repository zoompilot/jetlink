using System.ServiceProcess;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace Jetlink;

public static class Program
{
  /// <summary>The app, or with `--service` the service that the installer sets
  /// up for all users (Jetlink.iss).</summary>
  [STAThread]
  private static void Main(string[] arguments)
  {
    if (arguments.Contains("--service"))
    {
      ServiceBase.Run(new Service());
      return;
    }
    WinRT.ComWrappersSupport.InitializeComWrappers();
    Application.Start(parameters =>
    {
      SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread()));
      _ = new App();
    });
  }
}
