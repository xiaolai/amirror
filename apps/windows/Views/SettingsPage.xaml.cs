using Amirror.Windows.Services;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;

namespace Amirror.Windows.Views;

public sealed partial class SettingsPage : Page
{
    public AppViewModel ViewModel { get; private set; } = App.ViewModel;

    public string SelectedFpsTag
    {
        get => ViewModel.TargetFps.ToString();
        set
        {
            if (int.TryParse(value, out var fps) && ViewModel.TargetFps != fps)
            {
                ViewModel.TargetFps = fps;
            }
        }
    }

    public SettingsPage()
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
}
