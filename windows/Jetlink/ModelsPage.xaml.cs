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
    var rows = state.Sections.SelectMany(section => section.Models.Select((model, at) => (model, title: at == 0 ? section.Title : null))).ToList();
    // The cards there are stay, so that focus and open menus outlive an update.
    while (List.Children.Count > rows.Count) List.Children.RemoveAt(List.Children.Count - 1);
    while (List.Children.Count < rows.Count) List.Children.Add(new ModelCard());
    for (var i = 0; i < rows.Count; i++) ((ModelCard)List.Children[i]).Show(rows[i].model, rows[i].title);
  }

  private void RefreshList(object sender, RoutedEventArgs e) => App.Server.Send("refresh");

  private void ClearError(InfoBar sender, object args) => App.Server.Send("clear-error");

  private async void AddModel(object sender, RoutedEventArgs e)
  {
    var picker = new FileOpenPicker(App.Window.AppWindow.Id) { FileTypeFilter = { ".onnx" } };
    if (await picker.PickSingleFileAsync() is { } file) App.Server.Send($"import {file.Path}");
  }
}
