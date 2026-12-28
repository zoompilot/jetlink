using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Jetlink;

/// <summary>A Mark's tone as an icon: a disc, or a ring for work under way.</summary>
public sealed partial class ToneIcon : UserControl
{
  public ToneIcon() => InitializeComponent();

  public void Show(string tone) => VisualStateManager.GoToState(this, tone, useTransitions: false);
}
