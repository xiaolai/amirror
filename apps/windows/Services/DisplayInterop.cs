using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;
using Windows.Graphics;

namespace Amirror.Windows.Services;

public static partial class DisplayInterop
{
    [LibraryImport("User32.dll")]
    public static partial uint GetDpiForWindow(IntPtr hwnd);

    public static double GetScaleFactor(Window window)
    {
        var hwnd = WinRT.Interop.WindowNative.GetWindowHandle(window);
        if (hwnd == IntPtr.Zero)
        {
            return 1.0;
        }

        var dpi = GetDpiForWindow(hwnd);
        return dpi == 0 ? 1.0 : dpi / 96.0;
    }

    public static void SizeWindowInDips(Window window, double dipWidth, double dipHeight)
    {
        var scale = GetScaleFactor(window);
        var pxW = Math.Max(640, (int)Math.Round(dipWidth * scale));
        var pxH = Math.Max(480, (int)Math.Round(dipHeight * scale));
        window.AppWindow.Resize(new SizeInt32(pxW, pxH));
    }
}
