using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Jetlink;

/// <summary>What more than one page does with a piece of the state.</summary>
internal static class Ui
{
  public static void Show(this TextBlock block, string? text)
  {
    block.Text = text ?? "";
    block.Visibility = string.IsNullOrEmpty(text) ? Visibility.Collapsed : Visibility.Visible;
  }

  public static void Show(this ProgressBar bar, TextBlock caption, Progress? progress)
  {
    bar.Visibility = progress == null ? Visibility.Collapsed : Visibility.Visible;
    bar.IsIndeterminate = progress is { Frac: null };
    bar.Value = progress?.Frac ?? 0;
    caption.Show(progress?.Text);
  }

  public static void Show(this InfoBar bar, string? message)
  {
    bar.Message = message ?? "";
    bar.IsOpen = message != null;
  }

  /// <summary>One child for each item, keeping those there are, so that focus
  /// and open menus outlive an update.</summary>
  public static void Show<TView, TItem>(this Panel panel, IReadOnlyList<TItem> items, Action<TView, TItem> show) where TView : UIElement, new()
  {
    while (panel.Children.Count > items.Count) panel.Children.RemoveAt(panel.Children.Count - 1);
    for (var i = 0; i < items.Count; i++)
    {
      if (i == panel.Children.Count) panel.Children.Add(new TView());
      show((TView)panel.Children[i], items[i]);
    }
  }

  /// <summary>Asks what the command asks, then sends it.</summary>
  public static async void Perform(this Command command, XamlRoot root)
  {
    if (command.Confirm is { } ask)
    {
      var dialog = new ContentDialog
      {
        XamlRoot = root,
        Style = (Style)Application.Current.Resources["DefaultContentDialogStyle"],
        Title = ask.Title,
        Content = ask.Message,
        PrimaryButtonText = ask.Button,
        CloseButtonText = "Cancel",
        DefaultButton = ContentDialogButton.Primary,
      };
      if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
    }
    App.Server.Send(command.Send);
  }
}

/// <summary>A button the server described, or nothing.</summary>
public sealed partial class CommandButton : Button
{
  private Command? command;

  public CommandButton()
  {
    Visibility = Visibility.Collapsed;
    Click += (_, _) => command?.Perform(XamlRoot);
  }

  public void Show(Command? command)
  {
    if (command == this.command) return;
    this.command = command;
    Visibility = command == null ? Visibility.Collapsed : Visibility.Visible;
    Content = command?.Title;
    ToolTipService.SetToolTip(this, command?.Help);
  }
}
