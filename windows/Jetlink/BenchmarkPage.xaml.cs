using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;

namespace Jetlink;

/// <summary>Is this PC fast enough, and does it stay fast enough?</summary>
public sealed partial class BenchmarkPage : Page
{
  /// <summary>The report shown, so that a state with the same one leaves it alone.</summary>
  private string? report;

  public BenchmarkPage()
  {
    InitializeComponent();
    App.Server.Changed += Show;
    Show();
  }

  private void Show()
  {
    var benchmark = App.Server.State.Benchmark;
    Error.Show(App.Server.State.Error);
    Failure.Show(benchmark.Failure);
    ModelName.Text = benchmark.Model;

    var running = benchmark.Progress != null;
    Idle.Visibility = running ? Visibility.Collapsed : Visibility.Visible;
    Working.Visibility = running ? Visibility.Visible : Visibility.Collapsed;
    Short.Show(benchmark.Buttons[0]);
    Long.Show(benchmark.Buttons[1]);
    Short.IsEnabled = Long.IsEnabled = benchmark.Blocker == null;
    Blocker.Show(benchmark.Blocker);
    WorkBar.Show(WorkText, benchmark.Progress);
    SoFar.ItemsSource = benchmark.Figures;
    Cancel.Show(benchmark.Cancel);

    Show(benchmark.Result);
  }

  private void Show(Result? result)
  {
    if (result != null && result.Report == report) return;
    report = result?.Report;
    ResultSection.Visibility = result == null ? Visibility.Collapsed : Visibility.Visible;
    IntervalSection.Visibility = result is { Intervals.Length: > 0 } ? Visibility.Visible : Visibility.Collapsed;
    if (result == null) return;
    ResultTitle.Text = result.Title;
    VerdictIcon.Show(result.Verdict.Tone);
    Verdict.Text = result.Verdict.Text;
    FrameworkElementAutomationPeer.FromElement(Verdict)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
    Detail.Text = result.Detail;
    Figures.ItemsSource = result.Figures;
    Facts.ItemsSource = result.Facts;
    Intervals.ItemsSource = result.Intervals;
  }

  private void CopyReport(object sender, RoutedEventArgs e)
  {
    var data = new DataPackage();
    data.SetText(report);
    Clipboard.SetContent(data);
  }

  private void ClearError(InfoBar sender, object args) => App.Server.Send("clear-error");
}
