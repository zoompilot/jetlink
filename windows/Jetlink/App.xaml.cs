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
  public static readonly string Data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "jetlink");
  public static readonly string LogFile = Path.Combine(Data, "logs", "jetlink.log");
  public const string Background = "--background";

  private static readonly string[] arguments = Environment.GetCommandLineArgs();
  /// <summary>Set by a second Jetlink, to show this one's window.</summary>
  private static readonly EventWaitHandle opened = new(false, EventResetMode.AutoReset, "Jetlink.Opened", out isFirst);
  private static bool isFirst;

  public static ServerProcess Server { get; private set; } = null!;
  public static MainWindow Window { get; private set; } = null!;
  public static TrayIcon Tray { get; private set; } = null!;

  public App()
  {
    InitializeComponent();
    if (Option("--theme") is { } theme) RequestedTheme = Enum.Parse<ApplicationTheme>(theme, ignoreCase: true);
    UnhandledException += (_, e) => Server?.Log($"The app failed: {e.Exception}");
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

    var server = Path.Combine(AppContext.BaseDirectory, "server");
    Server = new(
      Path.Combine(server, "bin", "jetlink-server.exe"), $"app --backend trt --tensorrt-libs \"{Path.Combine(server, "lib", "tensorrt_libs")}\"", LogFile);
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
      SetThreadExecutionState(Server.State.KeepAwake ? 0x80000001 : 0x80000000);  // ES_CONTINUOUS, with ES_SYSTEM_REQUIRED
    };
    if (demo != null)
    {
      var state = WindowState.Parse(File.ReadAllText(demo));
      Server.Show(state, running: state.Engine != null);
    }
    else
    {
      Server.Start();
      _ = Window.CheckForUpdate();
    }
    if (!arguments.Contains(Background)) Window.Reveal();
  }

  /// <summary>Stops the server first, so that a GPU at work is let go cleanly.</summary>
  public static async void Quit()
  {
    Window.AppWindow.Hide();
    await Server.Stop();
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
    Add("Quit Jetlink", Quit);
    return menu;
  }

  private static string? Option(string name) =>
    Array.IndexOf(arguments, name) is >= 0 and var at && at + 1 < arguments.Length ? arguments[at + 1] : null;

  [DllImport("user32.dll")]
  private static extern bool AllowSetForegroundWindow(int process);

  [DllImport("kernel32.dll")]
  private static extern uint SetThreadExecutionState(uint flags);
}
