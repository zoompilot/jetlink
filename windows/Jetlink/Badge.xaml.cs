using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Jetlink;

/// <summary>A Mark, or nothing.</summary>
public sealed partial class Badge : UserControl
{
  private Mark? mark;

  public Badge() => InitializeComponent();

  /// <summary>Show, for a template's x:Bind.</summary>
  public Mark? Mark
  {
    get => mark;
    set => Show(value);
  }

  public void Show(Mark? mark)
  {
    if (mark == this.mark) return;
    this.mark = mark;
    Visibility = mark == null ? Visibility.Collapsed : Visibility.Visible;
    if (mark == null) return;
    Icon.Show(mark.Tone);
    Text.Text = mark.Text;
    ToolTipService.SetToolTip(this, mark.Help);
    AutomationProperties.SetHelpText(Text, mark.Help ?? "");
  }
}
