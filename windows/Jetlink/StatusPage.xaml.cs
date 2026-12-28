using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;

namespace Jetlink;

public sealed partial class StatusPage : Page
{
  public StatusPage()
  {
    InitializeComponent();
    App.Server.Changed += Show;
    Show();
  }

  private void Show()
  {
    var state = App.Server.State;
    Warning.Show(state.Warning);
    Error.Show(state.Error);
    Icon.Show(state.Summary.Tone);
    if (Headline.Text != state.Summary.Text)
    {
      Headline.Text = state.Summary.Text;
      FrameworkElementAutomationPeer.FromElement(Headline)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
    }
    Detail.Text = state.Detail;
    Power.Content = App.Server.Running ? "Stop server" : "Start server";
    Power.Style = (Style)Application.Current.Resources[App.Server.Running ? "DefaultButtonStyle" : "AccentButtonStyle"];
    Show(state.Frames);
    Show(state.Engine);
    Runtime.Show(state.Runtime);
  }

  private void Show(Frames? frames)
  {
    FrameSection.Visibility = frames == null ? Visibility.Collapsed : Visibility.Visible;
    if (frames == null) return;
    Headroom.Text = frames.Headroom;
    Figures.Text = string.Join(" · ", frames.Figures);
    Room.Show(frames.Badge);
    for (var i = 0; i < Legend.Children.Count; i++)
    {
      Bar.ColumnDefinitions[i].Width = new(frames.Stages[i].Ms, GridUnitType.Star);
      ((StageKey)Legend.Children[i]).Show(frames.Stages[i], i);
    }
    Rest.Width = new(Math.Max(0, frames.BudgetMs - frames.Stages.Sum(stage => stage.Ms)), GridUnitType.Star);
  }

  private void Show(Engine? engine)
  {
    ModelSection.Visibility = engine == null ? Visibility.Collapsed : Visibility.Visible;
    if (engine == null) return;
    ModelTitle.Text = engine.Title;
    ModelDetail.Show(engine.Detail);
    ModelBadge.Show(engine.Badge);
    Working.Visibility = engine.Progress == null ? Visibility.Collapsed : Visibility.Visible;
    WorkBar.Show(WorkText, engine.Progress);
    Buttons.Visibility = engine.Buttons.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    Buttons.Show<CommandButton, Command>(engine.Buttons, (button, command) => button.Show(command));
  }

  private void TogglePower(object sender, RoutedEventArgs e) => App.ToggleServer();

  private void ClearError(InfoBar sender, object args) => App.Server.Send("clear-error");
}
