using Amirror.Windows.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Amirror.Windows.Controls;

public sealed partial class MirrorSurface : UserControl
{
    public static readonly DependencyProperty StageTitleProperty =
        DependencyProperty.Register(nameof(StageTitle), typeof(string), typeof(MirrorSurface),
            new PropertyMetadata("No Device Attached"));

    public static readonly DependencyProperty StageDetailProperty =
        DependencyProperty.Register(nameof(StageDetail), typeof(string), typeof(MirrorSurface),
            new PropertyMetadata("D3D11VA SwapChainPanel ready. Connect an Android device over USB or Wi-Fi ADB."));

    public static readonly DependencyProperty HasLiveStreamProperty =
        DependencyProperty.Register(nameof(HasLiveStream), typeof(bool), typeof(MirrorSurface),
            new PropertyMetadata(false, OnHasLiveStreamChanged));

    public string StageTitle
    {
        get => (string)GetValue(StageTitleProperty);
        set => SetValue(StageTitleProperty, value);
    }

    public string StageDetail
    {
        get => (string)GetValue(StageDetailProperty);
        set => SetValue(StageDetailProperty, value);
    }

    public bool HasLiveStream
    {
        get => (bool)GetValue(HasLiveStreamProperty);
        set => SetValue(HasLiveStreamProperty, value);
    }

    public ColorMatrix LastColorMatrix { get; private set; } = ColorMatrix.Bt709;
    public ColorRange LastColorRange { get; private set; } = ColorRange.Limited;
    public uint LastWidth { get; private set; }
    public uint LastHeight { get; private set; }

    public MirrorSurface()
    {
        InitializeComponent();
    }

    public void ApplyPacketMetadata(in AmirrorVideoPacket packet)
    {
        LastWidth = packet.Width;
        LastHeight = packet.Height;
        LastColorMatrix = (ColorMatrix)packet.ColorMatrix;
        LastColorRange = (ColorRange)packet.ColorRange;
    }

    private static void OnHasLiveStreamChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is MirrorSurface surface)
        {
            surface.EmptyOverlay.Visibility = (bool)e.NewValue ? Visibility.Collapsed : Visibility.Visible;
        }
    }
}
