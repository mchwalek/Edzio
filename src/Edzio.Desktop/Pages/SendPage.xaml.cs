using Edzio.Desktop.Services;
using Edzio.Desktop.ViewModels;

namespace Edzio.Desktop.Pages;

public partial class SendPage : ContentPage
{
    private readonly SendViewModel _vm;

    public SendPage(SendViewModel vm)
    {
        InitializeComponent();
        _vm = vm;
        BindingContext = vm;
    }

    /// <summary>
    /// Handles files and folders dragged from Windows Explorer onto the page. Adds
    /// them to the current selection via <see cref="SendViewModel.AddPaths"/>.
    /// Does nothing if the native Windows drag arguments are not present. It must
    /// never throw or crash the page.
    /// </summary>
    private async void OnDrop(object? sender, DropEventArgs e)
    {
        try
        {
            var windowsArgs = e.PlatformArgs?.DragEventArgs;
            if (windowsArgs is null) return;

            if (!windowsArgs.DataView.Contains(Windows.ApplicationModel.DataTransfer.StandardDataFormats.StorageItems))
                return;

            var items = await windowsArgs.DataView.GetStorageItemsAsync();
            var paths = items
                .Where(i => i is Windows.Storage.StorageFile or Windows.Storage.StorageFolder)
                .Select(i => i.Path);
            _vm.AddPaths(paths);
        }
        catch (Exception ex)
        {
            EdzioLog.Warn("SendPage", $"Drag-and-drop failed: {ex.Message}");
        }
    }
}
