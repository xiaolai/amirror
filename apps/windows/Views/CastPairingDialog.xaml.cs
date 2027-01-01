using System.ComponentModel;
using Amirror.Windows.Services;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage.Streams;

namespace Amirror.Windows.Views;

public sealed partial class CastPairingDialog : ContentDialog
{
    public AppViewModel ViewModel { get; }
    private readonly DispatcherTimer _pollTimer = new() { Interval = TimeSpan.FromSeconds(1) };
    public string ManualPairingUrl { get; set; } = string.Empty;

    public CastPairingDialog(AppViewModel viewModel)
    {
        ViewModel = viewModel;
        InitializeComponent();
        _pollTimer.Tick += (_, _) => ViewModel.PollCastListenerStatus();
        Opened += OnOpened;
        Closed += OnClosed;
    }

    private void OnOpened(ContentDialog sender, ContentDialogOpenedEventArgs args)
    {
        ViewModel.PropertyChanged += OnViewModelPropertyChanged;
        if (!ViewModel.CastListenerActive) ViewModel.StartCastListener();
        _ = UpdateQrImageAsync();
        UpdateSeverity();
        _pollTimer.Start();
    }

    private void OnClosed(ContentDialog sender, ContentDialogClosedEventArgs args)
    {
        _pollTimer.Stop();
        ViewModel.PropertyChanged -= OnViewModelPropertyChanged;
    }

    private void OnViewModelPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(AppViewModel.CastQrPngBytes)) _ = UpdateQrImageAsync();
        if (e.PropertyName is nameof(AppViewModel.CastListenerActive) or nameof(AppViewModel.CastListenerStatus)) UpdateSeverity();
    }

    private void UpdateSeverity()
    {
        ListenerStatusBar.Severity = ViewModel.CastListenerActive ? InfoBarSeverity.Success : InfoBarSeverity.Informational;
    }

    private async Task UpdateQrImageAsync()
    {
        if (ViewModel.CastQrPngBytes is not { Length: > 0 } png)
        {
            QrCodeImage.Source = null;
            return;
        }
        var stream = new InMemoryRandomAccessStream();
        using (var writer = new DataWriter(stream.GetOutputStreamAt(0)))
        {
            writer.WriteBytes(png);
            await writer.StoreAsync();
            await writer.FlushAsync();
        }
        stream.Seek(0);
        var bmp = new BitmapImage();
        await bmp.SetSourceAsync(stream);
        QrCodeImage.Source = bmp;
    }

    private void OnNewCodeClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        args.Cancel = true;
        ViewModel.StartCastListener();
    }

    private void OnStopListenerClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        args.Cancel = true;
        ViewModel.StopCastListener();
    }

    private void OnCopyUrlClick(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrEmpty(ViewModel.CastPairingUrl)) return;
        var pkg = new DataPackage();
        pkg.SetText(ViewModel.CastPairingUrl);
        Clipboard.SetContent(pkg);
    }

    private void OnPairingUrlTextChanged(object sender, TextChangedEventArgs e)
    {
        if (ResultBar.IsOpen)
        {
            ResultBar.IsOpen = false;
            ResultBar.Message = string.Empty;
        }
    }

    private void OnValidateClick(object sender, RoutedEventArgs e)
    {
        var (ok, message) = ViewModel.ParseCastPairingUrl(ManualPairingUrl);
        ResultBar.Severity = ok ? InfoBarSeverity.Success : InfoBarSeverity.Error;
        ResultBar.Title = SpinaStrings.Get(ok ? "cast_valid_url" : "cast_invalid_url");
        ResultBar.Message = message;
        ResultBar.IsOpen = true;
    }
}
