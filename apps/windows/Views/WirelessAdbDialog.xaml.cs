using Amirror.Windows.Core;
using Amirror.Windows.Services;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Amirror.Windows.Views;

public sealed partial class WirelessAdbDialog : ContentDialog
{
    private readonly AppViewModel _viewModel;
    private bool _busy;

    public string EndpointInput { get; set; } = string.Empty;
    public string PairEndpointInput { get; set; } = string.Empty;
    public string PairingCodeInput { get; set; } = string.Empty;

    public WirelessAdbDialog(AppViewModel viewModel)
    {
        _viewModel = viewModel;
        EndpointInput = viewModel.LastWifiAdbEndpoint;
        InitializeComponent();
    }

    private void OnInputTextChanged(object sender, TextChangedEventArgs e)
    {
        if (!_busy && StatusBar.IsOpen)
        {
            StatusBar.IsOpen = false;
            StatusBar.Message = string.Empty;
        }
    }

    private void SetBusy(bool busy, bool isPair = false)
    {
        _busy = busy;
        IsPrimaryButtonEnabled = !busy;
        PairDeviceButton.IsEnabled = !busy;
        EndpointBox.IsEnabled = !busy;
        PairEndpointBox.IsEnabled = !busy;
        PairCodeBox.IsEnabled = !busy;
        PairBusyRing.IsActive = busy && isPair;
        PairBusyRing.Visibility = busy && isPair ? Visibility.Visible : Visibility.Collapsed;
    }

    private void ShowStatus(InfoBarSeverity severity, string title, string message)
    {
        StatusBar.Severity = severity;
        StatusBar.Title = title;
        StatusBar.Message = message;
        StatusBar.IsOpen = true;
    }

    private async void OnConnectClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        if (_busy)
        {
            args.Cancel = true;
            return;
        }

        var deferral = args.GetDeferral();
        try
        {
            SetBusy(true);
            ShowStatus(InfoBarSeverity.Informational, SpinaStrings.Get("status_connecting"), SpinaStrings.Get("wifi_status_running_connect"));

            var (status, message) = await _viewModel.ConnectWirelessAdbAsync(EndpointInput);
            switch (status)
            {
                case WirelessAdbConnectStatus.Connected:
                    args.Cancel = false;
                    return;
                case WirelessAdbConnectStatus.Unauthorized:
                    args.Cancel = true;
                    ShowStatus(
                        InfoBarSeverity.Warning,
                        SpinaStrings.Get("wifi_auth_required"),
                        SpinaStrings.Get("wifi_unauth_dialog_hint"));
                    return;
                default:
                    args.Cancel = true;
                    ShowStatus(InfoBarSeverity.Error, SpinaStrings.Get("wifi_conn_failed"), message);
                    return;
            }
        }
        finally
        {
            SetBusy(false);
            deferral.Complete();
        }
    }

    private async void OnPairDeviceClick(object sender, RoutedEventArgs e)
    {
        if (_busy)
        {
            return;
        }

        SetBusy(true, isPair: true);
        try
        {
            ShowStatus(InfoBarSeverity.Informational, SpinaStrings.Get("wifi_pairing"), SpinaStrings.Get("wifi_status_running_pair"));
            var (ok, message) = await _viewModel.PairWirelessAdbAsync(PairEndpointInput, PairingCodeInput);
            if (ok)
            {
                ShowStatus(InfoBarSeverity.Success, SpinaStrings.Get("wifi_paired"), SpinaStrings.Get("wifi_status_paired_enter_fmt").Replace("{msg}", message));
            }
            else
            {
                ShowStatus(InfoBarSeverity.Error, SpinaStrings.Get("wifi_pairing_failed"), message);
            }
        }
        finally
        {
            SetBusy(false);
        }
    }
}
