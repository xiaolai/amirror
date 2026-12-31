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
}
