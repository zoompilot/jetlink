using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Jetlink;

/// <summary>A model in the list, under its section's title when it is the first.</summary>
public sealed partial class ModelCard : UserControl
{
  private Model model = null!;

  public ModelCard() => InitializeComponent();

  public void Show(Model model, string? title)
  {
    this.model = model;
    SectionTitle.Show(title);
    Title.Text = model.Name;
    Tags.Text = "  " + string.Join("   ", model.Tags);  // after the space the line break gives
    Facts.Text = model.Detail;
    WorkBar.Show(WorkText, model.Progress);
    State.Show(model.Badge);
    Use.Show(model.Button);
    AutomationProperties.SetName(Use, $"{model.Button?.Title}, {model.Name}");
    More.Visibility = model.Menu.Length == 0 && model.Path == null ? Visibility.Collapsed : Visibility.Visible;
    AutomationProperties.SetName(More, $"More options for {model.Name}");
  }

  private void FillMenu(object? sender, object e)
  {
    Menu.Items.Clear();
    void Add(string text, Action action)
    {
      var item = new MenuFlyoutItem { Text = text };
      item.Click += (_, _) => action();
      Menu.Items.Add(item);
    }
    foreach (var command in model.Menu) Add(command.Title, () => command.Perform(XamlRoot));
    if (model.Path is { } path) Add("Show in File Explorer", () => Process.Start("explorer.exe", $"/select,\"{path}\""));
  }
}
