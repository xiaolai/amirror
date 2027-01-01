using System.Runtime.InteropServices;

namespace Amirror.Windows.Core;

public enum MirrorMouseButton
{
    Left = 0,
    Right = 1,
    Middle = 2,
}

public readonly record struct AspectFitRect(double X, double Y, double Width, double Height)
{
    public bool IsValid => Width > 0 && Height > 0;
}

public readonly record struct NormalizedPointer(double X, double Y, bool InsideVideo);

/// <summary>
/// Shared aspect-fit layout and input-mapping rules used by MirrorSurface and tests.
/// Right-click maps to Android Back (display action 0), middle-click maps to Home (display action 1).
/// </summary>
public static class InputMapping
{
    public const uint DisplayActionBack = 0;
    public const uint DisplayActionHome = 1;
    public const uint DisplayActionRecents = 2;
    public const uint DisplayActionExpandNotifications = 3;
    public const uint DisplayActionCollapsePanels = 4;
    public const uint DisplayActionRotate = 5, DisplayActionResizeDisplay = 6, DisplayActionResetVideo = 7;
    public const ulong PinchPointerIdFirst = 1UL, PinchPointerIdSecond = 2UL;
    public const double PinchInitialHalfSpan = 0.12, PinchMinHalfSpan = 0.02, PinchMaxHalfSpan = 0.48;

    public const uint TouchActionDown = 0;
    public const uint TouchActionUp = 1;
    public const uint TouchActionMove = 2;

    public const uint KeyActionDown = 0;
    public const uint KeyActionUp = 1;
    public const uint KeyActionTap = 2;

    public static AspectFitRect ComputeAspectFitRect(double containerW, double containerH, uint videoW, uint videoH)
    {
        if (containerW <= 0 || containerH <= 0)
        {
            return new AspectFitRect(0, 0, 0, 0);
        }

        if (videoW == 0 || videoH == 0)
        {
            return new AspectFitRect(0, 0, containerW, containerH);
        }

        var containerAspect = containerW / containerH;
        var videoAspect = (double)videoW / videoH;
        double fitW;
        double fitH;
        if (videoAspect > containerAspect)
        {
            fitW = containerW;
            fitH = containerW / videoAspect;
        }
        else
        {
            fitH = containerH;
            fitW = containerH * videoAspect;
        }

        var x = (containerW - fitW) * 0.5;
        var y = (containerH - fitH) * 0.5;
        return new AspectFitRect(x, y, fitW, fitH);
    }

    public static NormalizedPointer NormalizePointer(
        double surfaceX,
        double surfaceY,
        double surfaceW,
        double surfaceH,
        uint videoW,
        uint videoH)
    {
        var fit = ComputeAspectFitRect(surfaceW, surfaceH, videoW, videoH);
        if (!fit.IsValid)
        {
            return new NormalizedPointer(0, 0, false);
        }

        var relX = (surfaceX - fit.X) / fit.Width;
        var relY = (surfaceY - fit.Y) / fit.Height;
        var inside = relX >= 0.0 && relX <= 1.0 && relY >= 0.0 && relY <= 1.0;
        return new NormalizedPointer(
            Math.Clamp(relX, 0.0, 1.0),
            Math.Clamp(relY, 0.0, 1.0),
            inside);
    }

    public static (int Width, int Height)? ResolveEffectiveFlexPending(
        (int Width, int Height)? currentPending,
        (int Width, int Height)? queuedPending) =>
        currentPending ?? queuedPending;

    public static bool ShouldAbortFlexWatchdog((int Width, int Height)? latestTarget, int sentWidth, int sentHeight)
        => latestTarget is { } lt && (Math.Abs(lt.Width - sentWidth) > 2 || Math.Abs(lt.Height - sentHeight) > 2);

    public static bool ShouldSkipFlexResize(
        (int Width, int Height)? lastFrame,
        (int Width, int Height)? pendingTarget,
        int targetWidth,
        int targetHeight,
        bool force)
    {
        if (force) return false;
        if (pendingTarget is { } pt)
        {
            return Math.Abs(pt.Width - targetWidth) <= 2 && Math.Abs(pt.Height - targetHeight) <= 2;
        }
        return lastFrame is { } lf && Math.Abs(lf.Width - targetWidth) <= 2 && Math.Abs(lf.Height - targetHeight) <= 2;
    }

    public static bool TryResolvePinchStart(
        double surfaceX,
        double surfaceY,
        double surfaceW,
        double surfaceH,
        uint videoW,
        uint videoH,
        out NormalizedPointer norm)
    {
        norm = NormalizePointer(surfaceX, surfaceY, surfaceW, surfaceH, videoW, videoH);
        return norm.InsideVideo;
    }

    public static AmirrorInputEvent? MapMouseEvent(
        ulong sessionId,
        MirrorMouseButton button,
        uint touchAction,
        double surfaceX,
        double surfaceY,
        double surfaceW,
        double surfaceH,
        uint videoW,
        uint videoH)
    {
        if (sessionId == 0 || videoW == 0 || videoH == 0)
        {
            return null;
        }

        if (button == MirrorMouseButton.Right)
        {
            return touchAction == TouchActionDown
                ? new AmirrorInputEvent
                {
                    SessionId = sessionId,
                    Kind = (uint)InputKind.DisplayAction,
                    Action = DisplayActionBack,
                }
                : null;
        }

        if (button == MirrorMouseButton.Middle)
        {
            return touchAction == TouchActionDown
                ? new AmirrorInputEvent
                {
                    SessionId = sessionId,
                    Kind = (uint)InputKind.DisplayAction,
                    Action = DisplayActionHome,
                }
                : null;
        }

        var norm = NormalizePointer(surfaceX, surfaceY, surfaceW, surfaceH, videoW, videoH);
        if (touchAction == TouchActionDown && !norm.InsideVideo)
        {
            return null;
        }

        return new AmirrorInputEvent
        {
            SessionId = sessionId,
            Kind = (uint)InputKind.Touch,
            Action = touchAction,
            Arg0 = (int)Math.Clamp(videoW, 1u, ushort.MaxValue),
            Arg1 = (int)Math.Clamp(videoH, 1u, ushort.MaxValue),
            X = norm.X,
            Y = norm.Y,
        };
    }

    public static AmirrorInputEvent CreateScrollEvent(
        ulong sessionId,
        uint videoW,
        uint videoH,
        double wheelDeltaX,
        double wheelDeltaY)
    {
        return new AmirrorInputEvent
        {
            SessionId = sessionId,
            Kind = (uint)InputKind.Scroll,
            Action = 0,
            Arg0 = (int)Math.Clamp(videoW, 1u, ushort.MaxValue),
            Arg1 = (int)Math.Clamp(videoH, 1u, ushort.MaxValue),
            X = Math.Clamp(wheelDeltaX / 120.0, -16.0, 16.0),
            Y = Math.Clamp(wheelDeltaY / 120.0, -16.0, 16.0),
        };
    }

    /// <summary>
    /// Maps common Windows VirtualKey codes to Android KeyEvent constants (`AKEYCODE_*`).
    /// </summary>
    public static int MapVirtualKeyToAndroidKeycode(int virtualKey)
    {
        // Letters A..Z -> AKEYCODE_A (29)..AKEYCODE_Z (54)
        if (virtualKey is >= 0x41 and <= 0x5A)
        {
            return 29 + (virtualKey - 0x41);
        }
        // Digits 0..9 -> AKEYCODE_0 (7)..AKEYCODE_9 (16)
        if (virtualKey is >= 0x30 and <= 0x39)
        {
            return 7 + (virtualKey - 0x30);
        }

        return virtualKey switch
        {
            0x08 => 67,  // VK_BACK -> KEYCODE_DEL
            0x09 => 61,  // VK_TAB -> KEYCODE_TAB
            0x0D => 66,  // VK_RETURN -> KEYCODE_ENTER
            0x1B => 4,   // VK_ESCAPE -> KEYCODE_BACK
            0x20 => 62,  // VK_SPACE -> KEYCODE_SPACE
            0x21 => 92,  // VK_PRIOR -> KEYCODE_PAGE_UP
            0x22 => 93,  // VK_NEXT -> KEYCODE_PAGE_DOWN
            0x23 => 123, // VK_END -> KEYCODE_MOVE_END
            0x24 => 122, // VK_HOME -> KEYCODE_MOVE_HOME
            0x25 => 21,  // VK_LEFT -> KEYCODE_DPAD_LEFT
            0x26 => 19,  // VK_UP -> KEYCODE_DPAD_UP
            0x27 => 22,  // VK_RIGHT -> KEYCODE_DPAD_RIGHT
            0x28 => 20,  // VK_DOWN -> KEYCODE_DPAD_DOWN
            0x2E => 112, // VK_DELETE -> KEYCODE_FORWARD_DEL
            0xAD => 164, // VK_VOLUME_MUTE -> KEYCODE_VOLUME_MUTE
            0xAE => 25,  // VK_VOLUME_DOWN -> KEYCODE_VOLUME_DOWN
            0xAF => 24,  // VK_VOLUME_UP -> KEYCODE_VOLUME_UP
            0xBA => 74,  // VK_OEM_1 (;)
            0xBB => 70,  // VK_OEM_PLUS (=)
            0xBC => 55,  // VK_OEM_COMMA (,)
            0xBD => 69,  // VK_OEM_MINUS (-)
            0xBE => 56,  // VK_OEM_PERIOD (.)
            0xBF => 76,  // VK_OEM_2 (/)
            0xC0 => 68,  // VK_OEM_3 (`)
            0xDB => 71,  // VK_OEM_4 ([)
            0xDC => 73,  // VK_OEM_5 (\)
            0xDD => 72,  // VK_OEM_6 (])
            0xDE => 75,  // VK_OEM_7 (')
            _ => 0,
        };
    }

    public static uint PackMetaState(bool shift, bool ctrl, bool alt)
    {
        uint meta = 0;
        if (shift) meta |= 1u;      // AMETA_SHIFT_ON
        if (alt) meta |= 2u;        // AMETA_ALT_ON
        if (ctrl) meta |= 0x1000u;  // AMETA_CTRL_ON
        return meta;
    }

    /// <summary>
    /// Helper that packs scroll pixel position (x,y) into an 8-byte LE buffer expected by `amirror_send_input`.
    /// </summary>
    public static byte[] EncodeScrollPointBytes(uint videoW, uint videoH, double normX, double normY)
    {
        var w = Math.Max(1u, videoW);
        var h = Math.Max(1u, videoH);
        var px = (int)Math.Clamp(Math.Round(Math.Clamp(normX, 0.0, 1.0) * w), 0, w - 1);
        var py = (int)Math.Clamp(Math.Round(Math.Clamp(normY, 0.0, 1.0) * h), 0, h - 1);
        var buf = new byte[8];
        MemoryMarshal.Write(buf.AsSpan(0, 4), in px);
        MemoryMarshal.Write(buf.AsSpan(4, 4), in py);
        return buf;
    }

    public static bool IsPrintableVirtualKey(int virtualKey) =>
        virtualKey is >= 0x30 and <= 0x5A or 0x20 or >= 0xBA and <= 0xDE;

    public static byte[] EncodePointerIdBytes(ulong pointerId) => BitConverter.GetBytes(pointerId);
    public static AmirrorInputEvent CreateDisplayActionEvent(ulong sessionId, uint action, int arg0 = 0, int arg1 = 0) =>
        new() { SessionId = sessionId, Kind = (uint)InputKind.DisplayAction, Action = action, Arg0 = arg0, Arg1 = arg1 };

    public static object BuildSessionConfigRequest(
        string adbPath, string serial, string? hwSerial, string serverJar,
        string videoQuality, int maxFps, bool audioEnabled, bool stayAwake, bool autoReconnect,
        bool cameraMode, string cameraFacing, bool cameraTorch, bool flexDisplay, int flexW = 1080, int flexH = 1920, string? startApp = null)
    {
        var req = new Dictionary<string, object?> {
            ["op"] = Spina.Generated.AmirrorDispatchOps.SessionBuildConfig, ["adb_path"] = adbPath, ["port"] = 5037,
            ["serial"] = serial, ["hardware_serial"] = hwSerial, ["server_jar_path"] = serverJar, ["clipboard_agent_available"] = false,
            ["overrides"] = new { video_quality = videoQuality, max_fps = maxFps, audio_enabled = audioEnabled, stay_awake = stayAwake, auto_reconnect = autoReconnect },
        };
        if (cameraMode) { var f = cameraFacing == "front" ? "front" : "back"; req["camera_config"] = new { facing = f, torch = f == "back" && cameraTorch }; }
        else if (!string.IsNullOrWhiteSpace(startApp)) { req["start_app"] = startApp.Trim(); req["new_display"] = new { width = flexW, height = flexH, dpi = 240, flex_display = false, no_vd_destroy_content = false }; }
        else if (flexDisplay) req["new_display"] = new { width = flexW, height = flexH, dpi = 240, flex_display = true, no_vd_destroy_content = false };
        return req;
    }
}

public readonly record struct PinchPoint(ulong PointerId, uint Action, double X, double Y);
public sealed class PinchSession {
    public bool IsActive { get; private set; }
    private double _cx = 0.5, _cy = 0.5, _halfSpan = InputMapping.PinchInitialHalfSpan;
    private uint _vw = 1, _vh = 1;
    private PinchPoint[] Pair(uint action, Func<double, double, double, double, uint, uint, (double X1, double Y1, double X2, double Y2)?> solver) {
        if (solver(_cx, _cy, _halfSpan, 0.0, _vw, _vh) is not { } p) return [];
        var (a, b) = (new PinchPoint(InputMapping.PinchPointerIdFirst, action, p.X1 / _vw, p.Y1 / _vh), new PinchPoint(InputMapping.PinchPointerIdSecond, action, p.X2 / _vw, p.Y2 / _vh));
        return action == InputMapping.TouchActionUp ? [b, a] : [a, b];
    }
    public PinchPoint[] Begin(double cx, double cy, uint vw, uint vh, Func<double, double, double, double, uint, uint, (double, double, double, double)?> s) {
        IsActive = true; _cx = Math.Clamp(cx, 0.0, 1.0); _cy = Math.Clamp(cy, 0.0, 1.0); _vw = Math.Max(1u, vw); _vh = Math.Max(1u, vh); _halfSpan = InputMapping.PinchInitialHalfSpan;
        return Pair(InputMapping.TouchActionDown, s);
    }
    public PinchPoint[] ScaleBy(double factor, Func<double, double, double, double, uint, uint, (double, double, double, double)?> s, double? cx = null, double? cy = null) {
        if (!IsActive || !double.IsFinite(factor)) return [];
        if (cx is { } x) _cx = Math.Clamp(x, 0.0, 1.0);
        if (cy is { } y) _cy = Math.Clamp(y, 0.0, 1.0);
        _halfSpan = Math.Clamp(_halfSpan * Math.Max(0.05, factor), InputMapping.PinchMinHalfSpan, InputMapping.PinchMaxHalfSpan);
        return Pair(InputMapping.TouchActionMove, s);
    }
    public PinchPoint[] End(Func<double, double, double, double, uint, uint, (double, double, double, double)?> s) { if (!IsActive) return []; var pts = Pair(InputMapping.TouchActionUp, s); IsActive = false; return pts; }
}

public readonly record struct SessionLaunchPrefs(string VideoQuality, int TargetFps, bool AudioEnabled, bool KeepScreenAwake, bool AutoReconnect);
public static class SessionTargetResolver {
    public static AndroidDeviceRow? ResolveActiveDevice(string? activeSerial, IReadOnlyList<AndroidDeviceRow> allDevices) => string.IsNullOrEmpty(activeSerial) ? null : allDevices.FirstOrDefault(d => d.Serial == activeSerial);
    public static SessionLaunchPrefs ResolvePrefs(AndroidDeviceRow t, AndroidDeviceRow? sel, IReadOnlyDictionary<string, CoreDeviceProfile> profiles, SessionLaunchPrefs live, SessionLaunchPrefs defs) {
        if (string.Equals(t.Serial, sel?.Serial, StringComparison.Ordinal) || (!string.IsNullOrWhiteSpace(t.HardwareSerial) && string.Equals(t.HardwareSerial, sel?.HardwareSerial, StringComparison.Ordinal))) return live;
        return !string.IsNullOrWhiteSpace(t.HardwareSerial) && profiles.TryGetValue(t.HardwareSerial, out var p)
            ? new(p.MirrorVideoQuality, (int)p.MirrorFps, p.MirrorAudioEnabled, p.MirrorKeepPhoneScreenAwake, p.MirrorAutoReconnect) : defs;
    }
}

/// <summary>
/// Tracks forwarded Android keycodes across KeyDown/KeyUp so releasing Ctrl/Alt
/// before a modified key (e.g. Ctrl+C) still emits the matching Android KeyUp.
/// </summary>
public sealed class KeyPressTracker
{
    private readonly HashSet<int> _pressedKeycodes = [];

    public bool TryPress(int virtualKey, int androidKeycode, bool ctrlDown, bool altDown)
    {
        if (androidKeycode <= 0)
        {
            return false;
        }
        // Plain printable keys go through CharacterReceived (Latin/non-IME); modified keys go as keycodes.
        if (InputMapping.IsPrintableVirtualKey(virtualKey) && !ctrlDown && !altDown)
        {
            return false;
        }
        _pressedKeycodes.Add(androidKeycode);
        return true;
    }

    public bool TryRelease(int androidKeycode) =>
        androidKeycode > 0 && _pressedKeycodes.Remove(androidKeycode);

    public int[] DrainPressed()
    {
        if (_pressedKeycodes.Count == 0) return [];
        var copy = _pressedKeycodes.ToArray();
        _pressedKeycodes.Clear();
        return copy;
    }
}
