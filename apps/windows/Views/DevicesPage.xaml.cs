using Amirror.Windows.Core;
using Amirror.Windows.Services;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;

namespace Amirror.Windows.Views;

public sealed partial class DevicesPage : Page
{
    public AppViewModel ViewModel { get; private set; } = App.ViewModel;

    public DevicesPage()
    {
        InitializeComponent();
        MirrorStage.ViewModel = ViewModel;
    }

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        if (e.Parameter is AppViewModel vm)
        {
            ViewModel = vm;
            MirrorStage.ViewModel = vm;
            Bindings.Update();
        }
    }

    private async void OnMirrorActionClick(object sender, RoutedEventArgs e)
    {
        await ViewModel.StartOrStopMirrorAsync();
    }

    private async void OnCameraActionClick(object sender, RoutedEventArgs e) => await ViewModel.ToggleCameraModeAsync();
    private async void OnFlipCameraClick(object sender, RoutedEventArgs e) => await ViewModel.FlipCameraAsync();
    private async void OnTorchToggleClick(object sender, RoutedEventArgs e) => await ViewModel.ToggleCameraTorchAsync();
    private async void OnFlexDisplayClick(object sender, RoutedEventArgs e) => await ViewModel.ToggleFlexDisplayAsync();
    private void OnRecordToggleClick(object sender, RoutedEventArgs e) => ViewModel.ToggleRecording();
    private async void OnSaveScreenshotClick(object sender, RoutedEventArgs e) => await ViewModel.SaveScreenshotAsync();
    private async void OnCopyScreenshotClick(object sender, RoutedEventArgs e) => await ViewModel.CopyScreenshotAsync();

    private void OnBackActionClick(object sender, RoutedEventArgs e)
    {
        ViewModel.SendDisplayAction(InputMapping.DisplayActionBack);
    }

    private void OnHomeActionClick(object sender, RoutedEventArgs e)
    {
        ViewModel.SendDisplayAction(InputMapping.DisplayActionHome);
    }

    private async void OnRefreshClick(object sender, RoutedEventArgs e)
    {
        await ViewModel.RefreshDevicesAsync();
    }

    private async void OnConnectWifiAdbClick(object sender, RoutedEventArgs e)
    {
        var dialog = new WirelessAdbDialog(ViewModel)
        {
            XamlRoot = XamlRoot,
        };
        await dialog.ShowAsync();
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
