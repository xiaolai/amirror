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
    }

    private void OnQueryAppsClick(object sender, RoutedEventArgs e)
    {
        ViewModel.AppsStatus = ViewModel.HasSelectedOnlineDevice
            ? "App query requires live adb.exe shell access on an attached handset."
            : "Connect an online Android device to query installed apps.";
        Bindings.Update();
    }
}
