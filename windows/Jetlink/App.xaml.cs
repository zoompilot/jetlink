using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using WinUIEx;

namespace Jetlink;

/// <summary>The server, the window and the tray icon. Closing the window leaves
/// the other two. For screenshots, `--demo windows\Demo\driving.json` shows a
/// window with no server, `--page Models` a page and `--theme dark` a theme.</summary>
public partial class App : Application
{
  private static readonly string Mine = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "jetlink");
  public static readonly string Data = Service.Installed ? Service.Data : Mine;
  public static readonly string LogFile = ServerProcess.LogIn(Data);
  public const string Background = "--background";

  private static readonly string[] arguments = Environment.GetCommandLineArgs();
  /// <summary>Set by a second Jetlink, to show this one's window.</summary>
  private static readonly EventWaitHandle opened = new(false, EventResetMode.AutoReset, "Jetlink.Opened", out isFirst);
  private static bool isFirst;

  public static IServer Server { get; private set; } = null!;
  public static MainWindow Window { get; private set; } = null!;
  public static TrayIcon Tray { get; private set; } = null!;

  public App()
  {
    InitializeComponent();
    if (Option("--theme") is { } theme) RequestedTheme = Enum.Parse<ApplicationTheme>(theme, ignoreCase: true);
    UnhandledException += (_, e) =>
    {
      // In the user's own folder, where the service's log is not.
      var logs = Directory.CreateDirectory(Path.Combine(Mine, "logs")).FullName;
      File.AppendAllText(Path.Combine(logs, "app.log"), $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} The app failed: {e.Exception}\n");
    };
  }

  protected override void OnLaunched(LaunchActivatedEventArgs args)
  {
    var demo = Option("--demo");
    if (!isFirst && demo == null)
    {
      AllowSetForegroundWindow(-1);
      opened.Set();
      Environment.Exit(0);
    }

    // One server alone can have the comma, so with the service there is no other.
    Server = demo != null ? new DemoServer(WindowState.Parse(File.ReadAllText(demo)))
      : Service.Installed ? new ServiceClient(ServiceHost.Pipe)
      : ServerProcess.Installed("", Data);
    Tray = new(1, Path.Combine(AppContext.BaseDirectory, "Jetlink.ico"), "Jetlink");
    Window = new(Option("--page") ?? "Status");
    Tray.Selected += (_, _) => Window.Reveal();
    Tray.ContextMenu += (_, e) => e.Flyout = Menu();
    Tray.IsVisible = true;
    ThreadPool.RegisterWaitForSingleObject(opened, (_, _) => Window.DispatcherQueue.TryEnqueue(Window.Reveal), null, Timeout.Infinite, executeOnlyOnce: false);

    Server.Changed += () =>
    {
      var words = string.Join("\n", Server.State.Tray);
      Tray.Tooltip = words.Length > 127 ? words[..126] + "…" : words;
    };
    Server.Start();
    if (demo == null) _ = Window.CheckForUpdate();
    if (!arguments.Contains(Background)) Window.Reveal();
  }

  /// <summary>Stops its own server first, so that a GPU at work is let go cleanly.</summary>
  public static async void Quit()
  {
    Window.AppWindow.Hide();
    await Server.Close();
    Tray.Dispose();
    Environment.Exit(0);
  }

  public static void ToggleServer()
  {
    if (Server.Running) _ = Server.Stop();
    else Server.Start();
  }

  private static MenuFlyout Menu()
  {
    var menu = new MenuFlyout();
    void Add(string text, Action? action)
    {
      var item = new MenuFlyoutItem { Text = text, IsEnabled = action != null };
      item.Click += (_, _) => action?.Invoke();
      menu.Items.Add(item);
    }
    foreach (var line in Server.State.Tray) Add(line, null);
    menu.Items.Add(new MenuFlyoutSeparator());
    Add("Open Jetlink", Window.Reveal);
    Add(Server.Running ? "Stop server" : "Start server", ToggleServer);
    menu.Items.Add(new MenuFlyoutSeparator());
    Add(Service.Installed ? "Quit, server keeps running" : "Quit Jetlink", Quit);
    return menu;
  }

  private static string? Option(string name) =>
    Array.IndexOf(arguments, name) is >= 0 and var at && at + 1 < arguments.Length ? arguments[at + 1] : null;

  [DllImport("user32.dll")]
  private static extern bool AllowSetForegroundWindow(int process);
}
