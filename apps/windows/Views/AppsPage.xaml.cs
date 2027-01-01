using Amirror.Windows.Core;
using Amirror.Windows.Services;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;

namespace Amirror.Windows.Views;

public sealed partial class AppsPage : Page
{
    public AppViewModel ViewModel { get; private set; } = App.ViewModel;

    public AppsPage()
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
        if (ViewModel.CanRefreshApps && ViewModel.Apps.Count == 0)
        {
            _ = ViewModel.RefreshAppsAsync();
        }
    }

    private async void OnRefreshAppsClick(object sender, RoutedEventArgs e) => await ViewModel.RefreshAppsAsync();

    private async void OnToggleFavoriteClick(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: LaunchableApp app })
        {
            await ViewModel.ToggleFavoriteAppAsync(app);
        }
    }

    private async void OnLaunchAppClick(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: LaunchableApp app })
        {
            await ViewModel.LaunchAppAsync(app);
        }
    }
}
