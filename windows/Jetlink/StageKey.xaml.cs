using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Jetlink;

/// <summary>A stage's colour in the bar, its name and its time.</summary>
public sealed partial class StageKey : UserControl
{
  public StageKey() => InitializeComponent();

  public void Show(Stage stage, int index)
  {
    Swatch.Style = (Style)Application.Current.Resources[$"Stage{index}"];
    (Title.Text, Time.Text) = (stage.Title, stage.Text);
    ToolTipService.SetToolTip(this, stage.Detail);
  }
}
