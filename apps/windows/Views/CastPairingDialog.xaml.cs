using Amirror.Windows.Services;
using Microsoft.UI.Xaml.Controls;

namespace Amirror.Windows.Views;

public sealed partial class CastPairingDialog : ContentDialog
{
    private readonly AppViewModel _viewModel;
    public string PairingUrl { get; set; } = string.Empty;

    public CastPairingDialog(AppViewModel viewModel)
    {
        _viewModel = viewModel;
        InitializeComponent();
    }

    private void OnPairingUrlTextChanged(object sender, TextChangedEventArgs e)
    {
        if (ResultBar.IsOpen)
        {
            ResultBar.IsOpen = false;
            ResultBar.Message = string.Empty;
        }
    }

    private void OnValidateClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        args.Cancel = true;
        var (ok, message) = _viewModel.ParseCastPairingUrl(PairingUrl);
        ResultBar.Severity = ok ? InfoBarSeverity.Success : InfoBarSeverity.Error;
        ResultBar.Title = ok ? "Valid Pairing URL" : "Rejected";
        ResultBar.Message = message;
        ResultBar.IsOpen = true;
    }
}
