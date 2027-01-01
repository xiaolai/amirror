using Amirror.Windows.Core;
using Amirror.Windows.Services;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Amirror.Windows.Controls;

public sealed partial class MirrorSurface : UserControl
{
    public static readonly DependencyProperty StageTitleProperty =
        DependencyProperty.Register(nameof(StageTitle), typeof(string), typeof(MirrorSurface),
            new PropertyMetadata("No Device Attached"));

    public static readonly DependencyProperty StageDetailProperty =
        DependencyProperty.Register(nameof(StageDetail), typeof(string), typeof(MirrorSurface),
            new PropertyMetadata("Media Foundation + D3D11 SwapChainPanel ready. Connect an Android device over USB or Wi-Fi ADB."));

    public static readonly DependencyProperty HasLiveStreamProperty =
        DependencyProperty.Register(nameof(HasLiveStream), typeof(bool), typeof(MirrorSurface),
            new PropertyMetadata(false, OnHasLiveStreamChanged));

    public static readonly DependencyProperty OpusBadgeTextProperty =
        DependencyProperty.Register(nameof(OpusBadgeText), typeof(string), typeof(MirrorSurface),
            new PropertyMetadata("Opus: UNSUPPORTED"));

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

    public string OpusBadgeText
    {
        get => (string)GetValue(OpusBadgeTextProperty);
        set => SetValue(OpusBadgeTextProperty, value);
    }

    public ColorMatrix LastColorMatrix { get; private set; } = ColorMatrix.Bt709;
    public ColorRange LastColorRange { get; private set; } = ColorRange.Limited;
    public uint LastWidth { get; private set; }
    public uint LastHeight { get; private set; }

    public AppViewModel? ViewModel { get; set; }
    private readonly D3D11VideoPresenter _presenter = new();
    private readonly KeyPressTracker _keyTracker = new();
    private bool _leftButtonDown;
    private bool _pinchStarted;
    private bool _pinchActive;
    private uint _activePointerId;
    private Pointer? _capturedPointer;
    private double _lastPointerX;
    private double _lastPointerY;

    public string PresenterStatus => _presenter.StatusSummary;

    public MirrorSurface()
    {
        InitializeComponent();
        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
        GotFocus += OnGotFocus;
        LostFocus += OnLostFocus;
    }

    private void OnGotFocus(object sender, RoutedEventArgs e)
    {
        if (ViewModel is not null)
        {
            ViewModel.IsMirrorSurfaceFocused = true;
        }
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        _presenter.Attach(VideoSwapChainPanel, out _);
        UpdateSwapChainPanelLayout();
        if (ViewModel is not null)
        {
            ViewModel.AttachMirrorSurface(this);
            if (ViewModel.MirrorConnected && ViewModel.LatestDecodedFrame is { } frame)
            {
                PresentDecodedFrame(frame);
            }
        }
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        if (ViewModel is not null)
        {
            ViewModel.IsMirrorSurfaceFocused = false;
        }
        FlushPressedKeys();
        ViewModel?.DetachMirrorSurface(this);
        _presenter.Dispose();
    }

    private void OnLostFocus(object sender, RoutedEventArgs e)
    {
        if (ViewModel is not null)
        {
            ViewModel.IsMirrorSurfaceFocused = false;
        }
        FlushPressedKeys();
    }

    private void FlushPressedKeys()
    {
        if (ViewModel is null)
        {
            _ = _keyTracker.DrainPressed();
            return;
        }
        foreach (var kc in _keyTracker.DrainPressed())
        {
            ViewModel.SendKeyEvent(kc, InputMapping.KeyActionUp);
        }
    }

    public void ApplyPacketMetadata(in AmirrorVideoPacket packet)
    {
        LastWidth = packet.Width;
        LastHeight = packet.Height;
        LastColorMatrix = (ColorMatrix)packet.ColorMatrix;
        LastColorRange = (ColorRange)packet.ColorRange;
        UpdateSwapChainPanelLayout();
    }

    public bool PresentDecodedFrame(DecodedVideoFrame frame)
    {
        LastWidth = frame.Width;
        LastHeight = frame.Height;
        LastColorMatrix = frame.ColorMatrix;
        LastColorRange = frame.ColorRange;
        UpdateSwapChainPanelLayout();

        var ok = _presenter.PresentBgra(frame, out var err);
        if (ok)
        {
            VideoSwapChainPanel.Visibility = Visibility.Visible;
            EmptyOverlay.Visibility = Visibility.Collapsed;
            LiveStreamBadge.Visibility = Visibility.Visible;
            var backend = _presenter.UsingWarpFallback ? "WARP" : "D3D11";
            LiveStreamBadgeText.Text = $"{frame.Codec} {frame.Width}x{frame.Height} · {backend} CPU-upload";
        }
        else
        {
            VideoSwapChainPanel.Visibility = Visibility.Collapsed;
            EmptyOverlay.Visibility = Visibility.Visible;
            if (!string.IsNullOrWhiteSpace(err))
            {
                LiveStreamBadge.Visibility = Visibility.Visible;
                LiveStreamBadgeText.Text = err;
            }
            else
            {
                LiveStreamBadge.Visibility = Visibility.Collapsed;
            }
        }
        return ok;
    }

    private void OnStageSizeChanged(object sender, SizeChangedEventArgs e) {
        UpdateSwapChainPanelLayout();
        ViewModel?.NotifyMirrorStageResized(StageContainer.ActualWidth, StageContainer.ActualHeight, XamlRoot?.RasterizationScale ?? 1.0);
    }
    private void ReleaseActivePointerForPinch()
    {
        if (!_leftButtonDown) return;
        _leftButtonDown = false;
        if (_capturedPointer is { } ptr)
        {
            StageContainer.ReleasePointerCapture(ptr);
            _capturedPointer = null;
        }
        if (ViewModel is not null && LastWidth > 0 && LastHeight > 0)
        {
            ViewModel.SendPointerEvent(MirrorMouseButton.Left, InputMapping.TouchActionUp, _lastPointerX, _lastPointerY, StageContainer.ActualWidth, StageContainer.ActualHeight, LastWidth, LastHeight);
        }
    }
    private void OnStageManipulationStarting(object s, ManipulationStartingRoutedEventArgs e) { _pinchStarted = false; _pinchActive = false; }
    private void OnStageManipulationDelta(object s, ManipulationDeltaRoutedEventArgs e) {
        if (ViewModel == null || LastWidth == 0 || LastHeight == 0) return;
        NormalizedPointer n;
        if (!_pinchStarted) {
            if (!InputMapping.TryResolvePinchStart(e.Position.X, e.Position.Y, StageContainer.ActualWidth, StageContainer.ActualHeight, LastWidth, LastHeight, out n)) return;
            ReleaseActivePointerForPinch();
            _pinchActive = true; _pinchStarted = true;
            ViewModel.SendPinchGesture(0, n.X, n.Y, 1.0, LastWidth, LastHeight);
        } else {
            n = InputMapping.NormalizePointer(e.Position.X, e.Position.Y, StageContainer.ActualWidth, StageContainer.ActualHeight, LastWidth, LastHeight);
        }
        ViewModel.SendPinchGesture(1, n.X, n.Y, e.Delta.Scale, LastWidth, LastHeight); e.Handled = true;
    }
    private void OnStageManipulationCompleted(object s, ManipulationCompletedRoutedEventArgs e) {
        if (_pinchStarted && ViewModel != null && LastWidth > 0 && LastHeight > 0) ViewModel.SendPinchGesture(2, 0.5, 0.5, 1.0, LastWidth, LastHeight);
        _pinchStarted = false; _pinchActive = false;
    }

    private void UpdateSwapChainPanelLayout()
    {
        var w = StageContainer.ActualWidth;
        var h = StageContainer.ActualHeight;
        if (w <= 0 || h <= 0) return;

        var fit = InputMapping.ComputeAspectFitRect(w, h, LastWidth, LastHeight);
        if (fit.IsValid)
        {
            var panelW = Math.Max(1, Math.Round(fit.Width));
            var panelH = Math.Max(1, Math.Round(fit.Height));
            VideoSwapChainPanel.Width = panelW;
            VideoSwapChainPanel.Height = panelH;
            _presenter.UpdateDisplayTransform(panelW, panelH);
        }
    }

    private void OnSurfacePointerPressed(object sender, PointerRoutedEventArgs e)
    {
        Focus(FocusState.Pointer);
        if (ViewModel is null || LastWidth == 0 || LastHeight == 0) return;

        var pt = e.GetCurrentPoint(StageContainer);
        var props = pt.Properties;
        MirrorMouseButton button;
        if (props.IsRightButtonPressed)
        {
            button = MirrorMouseButton.Right;
        }
        else if (props.IsMiddleButtonPressed)
        {
            button = MirrorMouseButton.Middle;
        }
        else if (props.IsLeftButtonPressed)
        {
            // Ignore secondary or touch contacts while a drag or pinch is already active.
            if (_leftButtonDown || (_pinchActive && e.Pointer.PointerDeviceType == PointerDeviceType.Touch))
            {
                return;
            }
            button = MirrorMouseButton.Left;
        }
        else
        {
            return;
        }

        var accepted = ViewModel.SendPointerEvent(
            button,
            InputMapping.TouchActionDown,
            pt.Position.X,
            pt.Position.Y,
            StageContainer.ActualWidth,
            StageContainer.ActualHeight,
            LastWidth,
            LastHeight);

        if (accepted && button == MirrorMouseButton.Left)
        {
            _leftButtonDown = true;
            _activePointerId = pt.PointerId;
            _capturedPointer = e.Pointer;
            _lastPointerX = pt.Position.X;
            _lastPointerY = pt.Position.Y;
            StageContainer.CapturePointer(e.Pointer);
        }
        if (accepted)
        {
            e.Handled = true;
        }
    }

    private void OnSurfacePointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_leftButtonDown || _pinchActive || ViewModel is null || LastWidth == 0 || LastHeight == 0) return;
        var pt = e.GetCurrentPoint(StageContainer);
        if (pt.PointerId != _activePointerId) return;
        _lastPointerX = pt.Position.X;
        _lastPointerY = pt.Position.Y;

        ViewModel.SendPointerEvent(
            MirrorMouseButton.Left,
            InputMapping.TouchActionMove,
            pt.Position.X,
            pt.Position.Y,
            StageContainer.ActualWidth,
            StageContainer.ActualHeight,
            LastWidth,
            LastHeight);
        e.Handled = true;
    }

    private void OnSurfacePointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (!_leftButtonDown || ViewModel is null || LastWidth == 0 || LastHeight == 0) return;
        var pt = e.GetCurrentPoint(StageContainer);
        if (pt.PointerId != _activePointerId) return;

        _leftButtonDown = false;
        _capturedPointer = null;
        StageContainer.ReleasePointerCapture(e.Pointer);
        ViewModel.SendPointerEvent(
            MirrorMouseButton.Left,
            InputMapping.TouchActionUp,
            pt.Position.X,
            pt.Position.Y,
            StageContainer.ActualWidth,
            StageContainer.ActualHeight,
            LastWidth,
            LastHeight);
        e.Handled = true;
    }

    private void OnSurfacePointerCanceled(object sender, PointerRoutedEventArgs e)
    {
        var pt = e.GetCurrentPoint(StageContainer);
        if (!_leftButtonDown || pt.PointerId != _activePointerId)
        {
            return;
        }
        if (ViewModel is not null && LastWidth > 0 && LastHeight > 0)
        {
            ViewModel.SendPointerEvent(
                MirrorMouseButton.Left,
                InputMapping.TouchActionUp,
                pt.Position.X,
                pt.Position.Y,
                StageContainer.ActualWidth,
                StageContainer.ActualHeight,
                LastWidth,
                LastHeight);
        }
        _leftButtonDown = false;
        _capturedPointer = null;
    }

    private void OnSurfacePointerWheelChanged(object sender, PointerRoutedEventArgs e)
    {
        if (ViewModel is null || LastWidth == 0 || LastHeight == 0) return;
        var pt = e.GetCurrentPoint(StageContainer);
        var props = pt.Properties;
        if (InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control).HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down) && !props.IsHorizontalMouseWheel && props.MouseWheelDelta != 0) {
            if (!InputMapping.TryResolvePinchStart(pt.Position.X, pt.Position.Y, StageContainer.ActualWidth, StageContainer.ActualHeight, LastWidth, LastHeight, out var n)) return;
            ViewModel.SendPinchGesture(0, n.X, n.Y, 1.0, LastWidth, LastHeight);
            ViewModel.SendPinchGesture(1, n.X, n.Y, props.MouseWheelDelta > 0 ? 1.15 : 0.87, LastWidth, LastHeight);
            ViewModel.SendPinchGesture(2, n.X, n.Y, 1.0, LastWidth, LastHeight);
            e.Handled = true; return;
        }
        var deltaY = props.IsHorizontalMouseWheel ? 0 : props.MouseWheelDelta;
        var deltaX = props.IsHorizontalMouseWheel ? props.MouseWheelDelta : 0;
        ViewModel.SendScrollEvent(
            pt.Position.X,
            pt.Position.Y,
            StageContainer.ActualWidth,
            StageContainer.ActualHeight,
            LastWidth,
            LastHeight,
            deltaX,
            deltaY);
        e.Handled = true;
    }

    private void OnSurfaceKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (ViewModel is null || !ViewModel.IsMirrorSessionActive) return;
        var vk = (int)e.Key;
        var keycode = InputMapping.MapVirtualKeyToAndroidKeycode(vk);
        if (keycode == 0) return;

        // Preserve keyboard Tab / Shift+Tab focus traversal when no mirror session is active.
        var shift = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift).HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
        var ctrl = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control).HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
        var alt = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Menu).HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
        // Plain Latin printable keys route through CharacterReceived; modified/control keys route as keycodes.
        if (_keyTracker.TryPress(vk, keycode, ctrl, alt))
        {
            ViewModel.SendKeyEvent(keycode, InputMapping.KeyActionDown, InputMapping.PackMetaState(shift, ctrl, alt));
            e.Handled = true;
        }
    }

    private void OnSurfaceKeyUp(object sender, KeyRoutedEventArgs e)
    {
        if (ViewModel is null) return;
        var vk = (int)e.Key;
        var keycode = InputMapping.MapVirtualKeyToAndroidKeycode(vk);
        if (!_keyTracker.TryRelease(keycode)) return;

        var shift = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift).HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
        var ctrl = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control).HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
        var alt = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Menu).HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
        ViewModel.SendKeyEvent(keycode, InputMapping.KeyActionUp, InputMapping.PackMetaState(shift, ctrl, alt));
        e.Handled = true;
    }

    private void OnSurfaceCharacterReceived(UIElement sender, CharacterReceivedRoutedEventArgs args)
    {
        if (ViewModel is null) return;
        var ch = args.Character;
        if (ch < 0x20 || ch == 0x7F) return;
        ViewModel.SendTextCommit(ch.ToString());
        args.Handled = true;
    }

    private static void OnHasLiveStreamChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is MirrorSurface surface)
        {
            var live = (bool)e.NewValue;
            surface.VideoSwapChainPanel.Visibility = live ? Visibility.Visible : Visibility.Collapsed;
            surface.EmptyOverlay.Visibility = live ? Visibility.Collapsed : Visibility.Visible;
            if (!live)
            {
                surface.LiveStreamBadge.Visibility = Visibility.Collapsed;
                surface.LastWidth = 0;
                surface.LastHeight = 0;
                surface.FlushPressedKeys();
                surface._leftButtonDown = false;
            }
        }
    }
}
