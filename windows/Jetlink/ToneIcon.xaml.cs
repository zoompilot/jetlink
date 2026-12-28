using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Jetlink;

/// <summary>A Mark's tone as an icon: Windows' own badge, or a ring for work under way.</summary>
public sealed partial class ToneIcon : UserControl
{
  public ToneIcon() => InitializeComponent();

  public void Show(string tone)
  {
    Ring.IsActive = tone == "info";
    Disc.Visibility = Ring.IsActive ? Visibility.Collapsed : Visibility.Visible;
    var kind = tone switch { "good" => "Success", "warning" => "Caution", "bad" => "Critical", _ => "Informational" };
    Disc.Style = (Style)Application.Current.Resources[$"{kind}IconInfoBadgeStyle"];
    // Three dots for the neutral tone: Windows' "i" is lost in a disc this size.
    if (kind == "Informational") { Disc.IconSource = new FontIconSource { Glyph = "\uE712" }; }
    else { Disc.ClearValue(InfoBadge.IconSourceProperty); }
  }
}
