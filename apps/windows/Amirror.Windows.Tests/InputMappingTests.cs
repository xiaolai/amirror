using Amirror.Windows.Core;
using Xunit;

namespace Amirror.Windows.Tests;

public sealed class InputMappingTests
{
    [Fact]
    public void AspectFit_CentersPortraitVideoInLandscapeSurface()
    {
        var rect = InputMapping.ComputeAspectFitRect(1000, 500, 1080, 2400);
        Assert.True(rect.IsValid);
        Assert.Equal(500, rect.Height, precision: 2);
        Assert.Equal(225, rect.Width, precision: 2);
        Assert.Equal(387.5, rect.X, precision: 2);
        Assert.Equal(0, rect.Y, precision: 2);
    }

    [Fact]
    public void NormalizePointer_ClampsOutsideLetterboxAndTracksInsideFlag()
    {
        // Portrait 100x200 inside 200x200 square -> video spans x=[50..150], y=[0..200]
        var leftMargin = InputMapping.NormalizePointer(10, 100, 200, 200, 100, 200);
        Assert.False(leftMargin.InsideVideo);
        Assert.Equal(0.0, leftMargin.X, precision: 4);
        Assert.Equal(0.5, leftMargin.Y, precision: 4);

        var rightMargin = InputMapping.NormalizePointer(190, 250, 200, 200, 100, 200);
        Assert.False(rightMargin.InsideVideo);
        Assert.Equal(1.0, rightMargin.X, precision: 4);
        Assert.Equal(1.0, rightMargin.Y, precision: 4);

        var center = InputMapping.NormalizePointer(100, 100, 200, 200, 100, 200);
        Assert.True(center.InsideVideo);
        Assert.Equal(0.5, center.X, precision: 4);
        Assert.Equal(0.5, center.Y, precision: 4);
    }

    [Fact]
    public void MapMouseEvent_MapsRightClickToBackAndMiddleClickToHome()
    {
        var rightDown = InputMapping.MapMouseEvent(7, MirrorMouseButton.Right, InputMapping.TouchActionDown, 100, 100, 200, 200, 1080, 1920);
        Assert.NotNull(rightDown);
        Assert.Equal((uint)InputKind.DisplayAction, rightDown!.Value.Kind);
        Assert.Equal(InputMapping.DisplayActionBack, rightDown.Value.Action);
        Assert.Null(InputMapping.MapMouseEvent(7, MirrorMouseButton.Right, InputMapping.TouchActionUp, 100, 100, 200, 200, 1080, 1920));

        var midDown = InputMapping.MapMouseEvent(7, MirrorMouseButton.Middle, InputMapping.TouchActionDown, 100, 100, 200, 200, 1080, 1920);
        Assert.NotNull(midDown);
        Assert.Equal((uint)InputKind.DisplayAction, midDown!.Value.Kind);
        Assert.Equal(InputMapping.DisplayActionHome, midDown.Value.Action);
    }

    [Fact]
    public void MapMouseEvent_RejectsLeftDownInLetterboxMarginAndClampsMove()
    {
        var downInMargin = InputMapping.MapMouseEvent(9, MirrorMouseButton.Left, InputMapping.TouchActionDown, 5, 100, 200, 200, 100, 200);
        Assert.Null(downInMargin);

        var moveOutOfBounds = InputMapping.MapMouseEvent(9, MirrorMouseButton.Left, InputMapping.TouchActionMove, 220, -20, 200, 200, 100, 200);
        Assert.NotNull(moveOutOfBounds);
        Assert.Equal((uint)InputKind.Touch, moveOutOfBounds!.Value.Kind);
        Assert.Equal(1.0, moveOutOfBounds.Value.X, precision: 4);
        Assert.Equal(0.0, moveOutOfBounds.Value.Y, precision: 4);
    }

    [Fact]
    public void ScrollAndKeycodeMapping_ProduceValidAndroidEvents()
    {
        var scroll = InputMapping.CreateScrollEvent(4, 1080, 2400, 120, -240);
        Assert.Equal((uint)InputKind.Scroll, scroll.Kind);
        Assert.Equal(1.0, scroll.X, precision: 4);
        Assert.Equal(-2.0, scroll.Y, precision: 4);

        var pt = InputMapping.EncodeScrollPointBytes(1080, 2400, 0.5, 0.25);
        Assert.Equal(8, pt.Length);
        Assert.Equal(540, BitConverter.ToInt32(pt, 0));
        Assert.Equal(600, BitConverter.ToInt32(pt, 4));

        Assert.Equal(66, InputMapping.MapVirtualKeyToAndroidKeycode(0x0D)); // Enter
        Assert.Equal(67, InputMapping.MapVirtualKeyToAndroidKeycode(0x08)); // Backspace
        Assert.Equal(4, InputMapping.MapVirtualKeyToAndroidKeycode(0x1B));  // Escape -> Back
        Assert.Equal(29, InputMapping.MapVirtualKeyToAndroidKeycode(0x41)); // A
        Assert.Equal(7, InputMapping.MapVirtualKeyToAndroidKeycode(0x30));  // 0
        Assert.Equal(0x1003u, InputMapping.PackMetaState(shift: true, ctrl: true, alt: true));
    }

    [Fact]
    public void KeyPressTracker_EmitsKeyUpEvenWhenCtrlReleasedBeforeKey()
    {
        var tracker = new KeyPressTracker();
        // Plain 'C' (0x43) without Ctrl/Alt goes via CharacterReceived, not keycode.
        Assert.False(tracker.TryPress(0x43, 31, ctrlDown: false, altDown: false));
        Assert.False(tracker.TryRelease(31));

        // Ctrl+C pressed -> records Android KEYCODE_C (31).
        Assert.True(tracker.TryPress(0x43, 31, ctrlDown: true, altDown: false));
        // Even after Ctrl is released first (ctrlDown=false), C key-up MUST be consumed and forwarded.
        Assert.True(tracker.TryRelease(31));
        Assert.False(tracker.TryRelease(31));

        // DrainPressed emits remaining held keys on focus loss / stream stop.
        Assert.True(tracker.TryPress(0x41, 29, ctrlDown: false, altDown: true));
        Assert.Equal([29], tracker.DrainPressed());
        Assert.Empty(tracker.DrainPressed());
    }

    [Fact]
    public void LetterboxPressSequence_RejectsMarginDownAndSkipsCapture()
    {
        // Portrait 100x200 inside 200x200 square -> video spans x=[50..150].
        var downMargin = InputMapping.MapMouseEvent(1, MirrorMouseButton.Left, InputMapping.TouchActionDown, 10, 100, 200, 200, 100, 200);
        Assert.Null(downMargin);

        var downInside = InputMapping.MapMouseEvent(1, MirrorMouseButton.Left, InputMapping.TouchActionDown, 100, 100, 200, 200, 100, 200);
        Assert.NotNull(downInside);
        Assert.Equal(0.5, downInside!.Value.X, precision: 4);
    }

    [Fact]
    public void ShouldSkipFlexResize_AllowsReversalWhilePending()
    {
        Assert.False(InputMapping.ShouldSkipFlexResize((800, 640), (1000, 640), 800, 640, false));
        Assert.True(InputMapping.ShouldSkipFlexResize((800, 640), (1000, 640), 1000, 640, false));
        Assert.True(InputMapping.ShouldSkipFlexResize((800, 640), (1000, 640), 1002, 640, false));
        Assert.False(InputMapping.ShouldSkipFlexResize((800, 640), (1000, 640), 1003, 640, false));
        Assert.True(InputMapping.ShouldSkipFlexResize((800, 640), (1000, 640), 1000, 642, false));
        Assert.False(InputMapping.ShouldSkipFlexResize((800, 640), (1000, 640), 1000, 643, false));
        Assert.True(InputMapping.ShouldSkipFlexResize((800, 640), null, 800, 640, false));
        Assert.False(InputMapping.ShouldSkipFlexResize((800, 640), null, 800, 640, true));
        // If a watchdog clears currentPending while a reversal probe is debouncing, queuedPending keeps the reversal.
        var effectiveAfterTimeout = InputMapping.ResolveEffectiveFlexPending(currentPending: null, queuedPending: (1000, 640));
        Assert.False(InputMapping.ShouldSkipFlexResize((800, 640), effectiveAfterTimeout, 800, 640, false));
        Assert.Equal((900, 640), InputMapping.ResolveEffectiveFlexPending((900, 640), (1000, 640)));
        // Returning to A after A's watchdog cleared pending leaves no orphaned pending target.
        Assert.False(InputMapping.ShouldSkipFlexResize((800, 640), InputMapping.ResolveEffectiveFlexPending(null, null), 1000, 640, false));
    }

    [Fact]
    public void ParseRecordingOutcome_PreservesActiveWhenLastEventIsNull()
    {
        var (finId, active, msg) = AmirrorCoreSession.ParseRecordingOutcome(
            """{"active":true,"last_finalized_id":7,"last_event":null,"last_message":null}""");
        Assert.Equal(7UL, finId);
        Assert.True(active);
        Assert.Null(msg);

        var (savedId, savedActive, savedMsg) = AmirrorCoreSession.ParseRecordingOutcome(
            """{"active":false,"last_finalized_id":8,"last_event":8,"last_message":"clip.mp4"}""");
        Assert.Equal(8UL, savedId);
        Assert.False(savedActive);
        Assert.Equal("Saved recording: clip.mp4", savedMsg);
    }
}
