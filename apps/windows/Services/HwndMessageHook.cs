using System.Runtime.InteropServices;

namespace Amirror.Windows.Services;

/// <summary>
/// Subclasses the WinUI 3 main window HWND safely to receive Win32 `WM_CLIPBOARDUPDATE`,
/// `WM_IME_COMPOSITION` (`GCS_RESULTSTR`), and `Shell_NotifyIconW` callback messages,
/// restoring the original WndProc on dispose.
/// </summary>
public sealed class HwndMessageHook : IDisposable
{
    private const int GWLP_WNDPROC = -4;
    public const uint WM_IME_COMPOSITION = 0x010F;
    private const int GCS_RESULTSTR = 0x0800;

    private delegate IntPtr WndProcDelegate(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW", SetLastError = true)]
    private static extern IntPtr SetWindowLongPtrW(IntPtr hWnd, int nIndex, IntPtr dwNewLong);

    [DllImport("user32.dll", EntryPoint = "CallWindowProcW")]
    private static extern IntPtr CallWindowProcW(IntPtr lpPrevWndFunc, IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

    [DllImport("imm32.dll")]
    private static extern IntPtr ImmGetContext(IntPtr hWnd);

    [DllImport("imm32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ImmReleaseContext(IntPtr hWnd, IntPtr hIMC);

    [DllImport("imm32.dll", CharSet = CharSet.Unicode)]
    private static extern int ImmGetCompositionStringW(IntPtr hIMC, int dwIndex, IntPtr lpBuf, int dwBufLen);

    public static string? TryReadImeResultString(IntPtr hwnd, IntPtr lParam)
    {
        if (hwnd == IntPtr.Zero || ((int)lParam.ToInt64() & GCS_RESULTSTR) == 0)
        {
            return null;
        }

        var himc = ImmGetContext(hwnd);
        if (himc == IntPtr.Zero)
        {
            return null;
        }

        try
        {
            var byteLen = ImmGetCompositionStringW(himc, GCS_RESULTSTR, IntPtr.Zero, 0);
            if (byteLen <= 0)
            {
                return null;
            }
            var buffer = Marshal.AllocHGlobal(byteLen);
            try
            {
                var read = ImmGetCompositionStringW(himc, GCS_RESULTSTR, buffer, byteLen);
                if (read <= 0)
                {
                    return null;
                }
                return Marshal.PtrToStringUni(buffer, read / 2);
            }
            finally
            {
                Marshal.FreeHGlobal(buffer);
            }
        }
        finally
        {
            ImmReleaseContext(hwnd, himc);
        }
    }

    private IntPtr _hwnd;
    private IntPtr _prevWndProc;
    private WndProcDelegate? _procDelegate;
    private Func<uint, IntPtr, IntPtr, bool>? _handler;

    public bool Attach(IntPtr hwnd, Func<uint, IntPtr, IntPtr, bool> handler)
    {
        if (hwnd == IntPtr.Zero) return false;
        Detach();

        _hwnd = hwnd;
        _handler = handler;
        _procDelegate = WndProc;
        var procPtr = Marshal.GetFunctionPointerForDelegate(_procDelegate);
        _prevWndProc = SetWindowLongPtrW(hwnd, GWLP_WNDPROC, procPtr);
        if (_prevWndProc == IntPtr.Zero)
        {
            _hwnd = IntPtr.Zero;
            _handler = null;
            _procDelegate = null;
            return false;
        }
        return true;
    }

    private IntPtr WndProc(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam)
    {
        try
        {
            if (_handler?.Invoke(msg, wParam, lParam) == true)
            {
                return IntPtr.Zero;
            }
        }
        catch
        {
            // Never let exceptions escape across Win32 WndProc boundary.
        }
        return _prevWndProc != IntPtr.Zero
            ? CallWindowProcW(_prevWndProc, hWnd, msg, wParam, lParam)
            : IntPtr.Zero;
    }

    public void Detach()
    {
        if (_hwnd != IntPtr.Zero && _prevWndProc != IntPtr.Zero)
        {
            try
            {
                SetWindowLongPtrW(_hwnd, GWLP_WNDPROC, _prevWndProc);
            }
            catch
            {
                // Ignore window teardown races.
            }
        }
        _hwnd = IntPtr.Zero;
        _prevWndProc = IntPtr.Zero;
        _handler = null;
        _procDelegate = null;
    }

    public void Dispose() => Detach();
}
