using Amirror.Windows.Services;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;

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

    private void OnRefreshFilesClick(object sender, RoutedEventArgs e)
    {
        ViewModel.RefreshRemoteFiles();
        Bindings.Update();
    }
}
