using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;

namespace Jetlink;

/// <summary>What the server writes, as it comes.</summary>
public sealed partial class LogsPage : Page
{
  public LogsPage()
  {
    InitializeComponent();
    Loaded += (_, _) =>
    {
      App.Server.Logged += Show;
      Show();
      Scroll.ChangeView(null, Scroll.ScrollableHeight, null, disableAnimation: true);
    };
    Unloaded += (_, _) => App.Server.Logged -= Show;
  }

  private void Show()
  {
    var atEnd = Scroll.VerticalOffset >= Scroll.ScrollableHeight - 1;
    Lines.Text = string.Join("\n", App.Server.Lines);
    Scroll.UpdateLayout();
    if (atEnd) Scroll.ChangeView(null, Scroll.ScrollableHeight, null, disableAnimation: true);
  }

  private void Copy(object sender, RoutedEventArgs e)
  {
    var data = new DataPackage();
    data.SetText(Lines.Text);
    Clipboard.SetContent(data);
  }

  private void ShowFile(object sender, RoutedEventArgs e) => Process.Start("explorer.exe", $"/select,\"{App.LogFile}\"");
}
