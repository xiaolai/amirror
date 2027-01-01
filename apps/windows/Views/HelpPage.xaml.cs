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
            ShowStatus(InfoBarSeverity.Success, $"Exported redacted diagnostics to {file.Name}.");
        }
        catch (Exception ex)
        {
            ShowStatus(InfoBarSeverity.Error, $"Failed to export diagnostics: {ex.Message}");
        }
    }

    private async void OnResetSettingsClick(object sender, RoutedEventArgs e)
    {
        var dialog = new ContentDialog
        {
            Title = "Reset all settings?",
            Content = "Resets video, audio, keyboard, clipboard, and general preferences plus per-device overrides to defaults. Saved Wi-Fi endpoints are kept.",
            PrimaryButtonText = "Reset Settings",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = XamlRoot,
        };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary)
        {
            if (ViewModel.ResetAllSettings())
                ShowStatus(InfoBarSeverity.Success, "All settings reset to defaults.");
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
