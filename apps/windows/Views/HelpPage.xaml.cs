using Amirror.Windows.Services;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;
using Windows.Storage;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace Amirror.Windows.Views;

public sealed partial class HelpPage : Page
{
    public AppViewModel ViewModel { get; private set; } = App.ViewModel;

    public HelpPage()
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

    private async void OnExportDiagnosticsClick(object sender, RoutedEventArgs e)
    {
        if (App.MainWindowHandle == IntPtr.Zero)
        {
            ShowStatus(InfoBarSeverity.Warning, "Unable to open save dialog: main window handle missing.");
            return;
        }
        var picker = new FileSavePicker
        {
            SuggestedFileName = $"amirror-diagnostics-{DateTime.UtcNow:yyyyMMdd-HHmmss}",
            DefaultFileExtension = ".txt",
        };
        picker.FileTypeChoices.Add("Text file", [".txt"]);
        InitializeWithWindow.Initialize(picker, App.MainWindowHandle);
        var file = await picker.PickSaveFileAsync();
        if (file is null) return;
        try
        {
            await FileIO.WriteTextAsync(file, ViewModel.BuildDiagnosticsReport());
            ShowStatus(InfoBarSeverity.Success, SpinaStrings.Get("diag_export_ok_fmt").Replace("{name}", file.Name));
        }
        catch (Exception ex)
        {
            ShowStatus(InfoBarSeverity.Error, SpinaStrings.Get("diag_export_failed_fmt").Replace("{reason}", ex.Message));
        }
    }

    private async void OnResetSettingsClick(object sender, RoutedEventArgs e)
    {
        var dialog = new ContentDialog
        {
            Title = SpinaStrings.Get("settings_reset_title"),
            Content = SpinaStrings.Get("settings_reset_body"),
            PrimaryButtonText = SpinaStrings.Get("settings_reset_confirm_btn"),
            CloseButtonText = SpinaStrings.Get("common_cancel"),
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = XamlRoot,
        };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary)
        {
            if (ViewModel.ResetAllSettings())
                ShowStatus(InfoBarSeverity.Success, SpinaStrings.Get("settings_reset_done"));
            else
                ShowStatus(InfoBarSeverity.Error, ViewModel.StatusMessage);
        }
    }

    private void ShowStatus(InfoBarSeverity severity, string message)
    {
        ActionStatusBar.Severity = severity;
        ActionStatusBar.Message = message;
        ActionStatusBar.IsOpen = true;
    }
}
