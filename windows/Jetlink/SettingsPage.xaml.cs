using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Win32;

namespace Jetlink;

public sealed partial class SettingsPage : Page
{
  private static readonly string models = (Service.Installed ? null : Environment.GetEnvironmentVariable("JETLINK_CACHE")) ?? App.Data;
  private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";

  public SettingsPage()
  {
    InitializeComponent();
    SignIn.IsOn = Registry.GetValue($@"HKEY_CURRENT_USER\{RunKey}", "Jetlink", null) != null;
    if (Service.Installed)
    {
      SignInText.Text = "Shows its icon in the notification area.";
      BootText.Text = "On. Jetlink serves the comma from when the PC starts, with nobody signed in.";
    }
    Folder.Text = models;
    About.Text = $"Jetlink {MainWindow.AppVersion}";
  }

  private void SetSignIn(object sender, RoutedEventArgs e)
  {
    using var run = Registry.CurrentUser.CreateSubKey(RunKey);
    if (SignIn.IsOn) run.SetValue("Jetlink", $"\"{Environment.ProcessPath}\" {App.Background}");
    else run.DeleteValue("Jetlink", throwOnMissingValue: false);
  }

  private void OpenFolder(object sender, RoutedEventArgs e) => Process.Start("explorer.exe", $"\"{models}\"");

  private async void CheckForUpdate(object sender, RoutedEventArgs e)
  {
    CheckNow.IsEnabled = false;
    UpdateText.Text = await App.Window.CheckForUpdate();
    CheckNow.IsEnabled = true;
  }
}
