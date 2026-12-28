using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Windows.Storage.Pickers;

namespace Jetlink;

public sealed partial class ModelsPage : Page
{
  public ModelsPage()
  {
    InitializeComponent();
    App.Server.Changed += Show;
    Show();
  }

  private void Show()
  {
    var state = App.Server.State;
    Refresh.IsEnabled = Add.IsEnabled = state.Engine != null;
    Disk.Show(state.Disk);
    Error.Show(state.Error);
    Warning.Title = state.ListWarning?.Text;
    Warning.Show(state.ListWarning?.Help);
    Placeholder.Show(state.Placeholder);
    var rows = state.Sections.SelectMany(section => section.Models.Select((model, at) => (model, title: at == 0 ? section.Title : null)));
    List.Show<ModelCard, (Model model, string? title)>(rows.ToList(), (card, row) => card.Show(row.model, row.title));
  }

  private void RefreshList(object sender, RoutedEventArgs e) => App.Server.Send("refresh");

  private void ClearError(InfoBar sender, object args) => App.Server.Send("clear-error");

  private async void AddModel(object sender, RoutedEventArgs e)
  {
    var picker = new FileOpenPicker(App.Window.AppWindow.Id) { FileTypeFilter = { ".onnx" } };
    if (await picker.PickSingleFileAsync() is { } file) App.Server.Send($"import {file.Path}");
  }
}
