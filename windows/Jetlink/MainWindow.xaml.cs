using System.Text.Json;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using WinUIEx;

namespace Jetlink;

public sealed partial class MainWindow : Window
{
  public static readonly string AppVersion = typeof(MainWindow).Assembly.GetName().Version!.ToString(3);

  public MainWindow(string page)
  {
    InitializeComponent();
    ExtendsContentIntoTitleBar = true;
    SetTitleBar(Bar);
    AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Jetlink.ico"));
    // The caption buttons do not follow the app's theme by themselves.
    void Theme() => AppWindow.TitleBar.PreferredTheme = Root.ActualTheme == ElementTheme.Dark ? TitleBarTheme.Dark : TitleBarTheme.Light;
    Root.ActualThemeChanged += (_, _) => Theme();
    Theme();

    var size = WindowManager.Get(this);
    (size.MinWidth, size.MinHeight) = (480, 400);
    this.CenterOnScreen(1000, 700);
    AppWindow.Closing += (_, closing) =>
    {
      closing.Cancel = true;
      if (App.Tray.IsRegistered) AppWindow.Hide();
      else App.Quit();
    };
    // SettingsItem is there from now on.
    Nav.Loaded += (_, _) => Go(page);
  }

  public void Reveal()
  {
    AppWindow.Show();
    Activate();
    this.SetForegroundWindow();
  }

  public void Go(string page) =>
    Nav.SelectedItem = Nav.MenuItems.FirstOrDefault(item => (string)((NavigationViewItem)item).Tag == page) ?? Nav.SettingsItem;

  /// <summary>Shows a newer release, and says what it found.</summary>
  public async Task<string> CheckForUpdate()
  {
    try
    {
      using var http = new HttpClient();
      http.DefaultRequestHeaders.UserAgent.ParseAdd("Jetlink");
      using var release = JsonDocument.Parse(await http.GetStringAsync("https://api.github.com/repos/zoompilot/jetlink/releases/latest"));
      var latest = release.RootElement.GetProperty("tag_name").GetString()!.TrimStart('v');
      if (new Version(latest) <= new Version(AppVersion)) return "This is the latest version.";
      Update.Message = $"Jetlink {latest} is out. This is {AppVersion}.";
      UpdatePage.NavigateUri = new Uri(release.RootElement.GetProperty("html_url").GetString()!);
      Update.IsOpen = true;
      return $"Jetlink {latest} is available.";
    }
    catch (Exception error) when (error is HttpRequestException or TaskCanceledException)
    {
      return $"Could not check for updates: {error.Message}";
    }
  }

  private void TogglePane(object sender, object args) => Nav.IsPaneOpen = !Nav.IsPaneOpen;

  private void Navigate(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
  {
    var page = args.IsSettingsSelected ? typeof(SettingsPage) : ((NavigationViewItem)args.SelectedItem).Tag switch
    {
      "Models" => typeof(ModelsPage),
      "Benchmark" => typeof(BenchmarkPage),
      "Logs" => typeof(LogsPage),
      _ => typeof(StatusPage),
    };
    Pages.Navigate(page, null, args.RecommendedNavigationTransitionInfo);
  }
}
