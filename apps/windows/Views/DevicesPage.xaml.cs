using Amirror.Windows.Services;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;

namespace Amirror.Windows.Views;

public sealed partial class DevicesPage : Page
{
    public AppViewModel ViewModel { get; private set; } = App.ViewModel;

    public InfoBarSeverity BannerSeverity => ViewModel.IsPreviewFixtureMode
        ? InfoBarSeverity.Informational
        : ViewModel.CoreAvailable
            ? (ViewModel.HasSelectedOnlineDevice ? InfoBarSeverity.Success : InfoBarSeverity.Informational)
            : InfoBarSeverity.Warning;

    public string BannerTitle => ViewModel.IsPreviewFixtureMode
        ? "Preview Fixture"
        : ViewModel.CoreAvailable
            ? (ViewModel.HasSelectedOnlineDevice ? "Device Ready" : "Waiting for Device")
            : "Core Unavailable";

    public DevicesPage()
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

    private void OnRefreshClick(object sender, RoutedEventArgs e)
    {
        ViewModel.RefreshDevices();
        Bindings.Update();
    }

    private async void OnPairHelperClick(object sender, RoutedEventArgs e)
    {
        var dialog = new CastPairingDialog(ViewModel)
        {
            XamlRoot = XamlRoot,
        };
        await dialog.ShowAsync();
    }
}
