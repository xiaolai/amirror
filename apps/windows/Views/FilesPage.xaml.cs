using Amirror.Windows.Core;
using Amirror.Windows.Services;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace Amirror.Windows.Views;

public sealed partial class FilesPage : Page
{
    public AppViewModel ViewModel { get; private set; } = App.ViewModel;

    public FilesPage()
    {
        InitializeComponent();
    }

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        if (e.Parameter is AppViewModel vm)
        {
            ViewModel = vm;
            Bindings.Update();
        }
    }

    private async void OnRefreshFilesClick(object sender, RoutedEventArgs e)
    {
        await ViewModel.RefreshRemoteFilesAsync();
    }

    private async void OnPushFileClick(object sender, RoutedEventArgs e)
    {
        if (App.MainWindowHandle == IntPtr.Zero)
        {
            ViewModel.FilesStatus = "Push unavailable: main window handle missing.";
            return;
        }

        var picker = new FileOpenPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, App.MainWindowHandle);
        var file = await picker.PickSingleFileAsync();
        if (file is not null)
        {
            await ViewModel.QueuePushFileAsync(file.Path);
        }
    }

    private async void OnPullFileClick(object sender, RoutedEventArgs e)
    {
        if (RemoteFilesListView.SelectedItem is not RemoteFileEntry entry || entry.Directory)
        {
            ViewModel.FilesStatus = "Select a file (not a folder) in the remote list before pulling.";
            return;
        }
        if (App.MainWindowHandle == IntPtr.Zero)
        {
            ViewModel.FilesStatus = "Pull unavailable: main window handle missing.";
            return;
        }

        var picker = new FolderPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, App.MainWindowHandle);
        var folder = await picker.PickSingleFolderAsync();
        if (folder is not null)
        {
            var destPath = Path.Combine(folder.Path, entry.Name);
            await ViewModel.QueuePullFileAsync(entry.Name, destPath);
        }
    }

    private async void OnCancelTransferClick(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: string id } && !string.IsNullOrWhiteSpace(id))
        {
            await ViewModel.CancelTransferAsync(id);
        }
    }
}
