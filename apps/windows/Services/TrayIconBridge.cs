using System.Runtime.InteropServices;

namespace Amirror.Windows.Services;

/// <summary>
/// Real Win32 `Shell_NotifyIconW` system tray icon with full Win11 `NOTIFYICONDATAW` (976 bytes on 64-bit),
/// Explorer `TaskbarCreated` re-registration, `WM_NULL` post after `TrackPopupMenu`,
/// context menu (Show / Status / Quit), and clean `NIM_DELETE` teardown on exit.
/// </summary>
public sealed class TrayIconBridge : IDisposable
{
    public const uint WM_TRAYICON = 0x8001; // WM_APP + 1
    private const uint WM_NULL = 0x0000;
    private const uint WM_RBUTTONUP = 0x0205;
    private const uint WM_LBUTTONDBLCLK = 0x0203;
    private const uint WM_CONTEXTMENU = 0x007B;

    private const uint NIM_ADD = 0x00000000;
    private const uint NIM_MODIFY = 0x00000001;
    private const uint NIM_DELETE = 0x00000002;
    private const uint NIF_MESSAGE = 0x00000001;
    private const uint NIF_ICON = 0x00000002;
    private const uint NIF_TIP = 0x00000004;

    private const uint MF_STRING = 0x00000000;
    private const uint MF_SEPARATOR = 0x00000800;
    private const uint MF_GRAYED = 0x00000001;
    private const uint TPM_RIGHTBUTTON = 0x0002;
    private const uint TPM_RETURNCMD = 0x0100;
    private const uint TPM_NONOTIFY = 0x0080;

    private const int CmdShow = 1001;
    private const int CmdQuit = 1002;
    private const int IDI_APPLICATION = 32512;

    /// <summary>
    /// Full Windows Vista/10/11 `NOTIFYICONDATAW` layout (976 bytes on 64-bit Windows).
    /// </summary>
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct NOTIFYICONDATAW
    {
        public uint cbSize;
        public IntPtr hWnd;
        public uint uID;
        public uint uFlags;
        public uint uCallbackMessage;
        public IntPtr hIcon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string szTip;
        public uint dwState;
        public uint dwStateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string szInfo;
        public uint uTimeoutOrVersion;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
        public string szInfoTitle;
        public uint dwInfoFlags;
        public Guid guidItem;
        public IntPtr hBalloonIcon;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT
    {
        public int X;
        public int Y;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool Shell_NotifyIconW(uint dwMessage, ref NOTIFYICONDATAW lpData);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr LoadIconW(IntPtr hInstance, IntPtr lpIconName);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern uint RegisterWindowMessageW(string lpString);

    [DllImport("user32.dll")]
    private static extern IntPtr CreatePopupMenu();

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AppendMenuW(IntPtr hMenu, uint uFlags, nuint uIDNewItem, string? lpNewItem);

    [DllImport("user32.dll")]
    private static extern uint TrackPopupMenu(IntPtr hMenu, uint uFlags, int x, int y, int nReserved, IntPtr hWnd, IntPtr prcRect);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool PostMessageW(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyMenu(IntPtr hMenu);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetCursorPos(out POINT lpPoint);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    private IntPtr _hwnd;
    private bool _added;
    private uint _taskbarCreatedMsg;
    private string _statusText = "No Android device connected";
    private string _baseTip = "amirror";
    private readonly Action _onShow;
    private readonly Action _onQuit;

    public bool IsActive => _added;

    public TrayIconBridge(Action onShow, Action onQuit)
    {
        _onShow = onShow;
        _onQuit = onQuit;
    }

    public bool Attach(IntPtr hwnd, string tip = "amirror")
    {
        if (hwnd == IntPtr.Zero) return false;
        Detach();
        _hwnd = hwnd;
        _baseTip = string.IsNullOrWhiteSpace(tip) ? "amirror" : tip;
        if (OperatingSystem.IsWindows())
        {
            _taskbarCreatedMsg = RegisterWindowMessageW("TaskbarCreated");
        }
        return AddIcon();
    }

    private bool AddIcon()
    {
        if (_hwnd == IntPtr.Zero) return false;
        var data = new NOTIFYICONDATAW
        {
            cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
            hWnd = _hwnd,
            uID = 1,
            uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP,
            uCallbackMessage = WM_TRAYICON,
            hIcon = LoadIconW(IntPtr.Zero, (IntPtr)IDI_APPLICATION),
            szTip = TruncateTip(_baseTip),
        };
        _added = Shell_NotifyIconW(NIM_ADD, ref data);
        return _added;
    }

    public void UpdateStatus(string status)
    {
        _statusText = string.IsNullOrWhiteSpace(status) ? "Idle" : status;
        if (!_added || _hwnd == IntPtr.Zero) return;

        var data = new NOTIFYICONDATAW
        {
            cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
            hWnd = _hwnd,
            uID = 1,
            uFlags = NIF_TIP,
            szTip = TruncateTip($"{_baseTip} — {_statusText}"),
        };
        _ = Shell_NotifyIconW(NIM_MODIFY, ref data);
    }

    public bool HandleWindowMessage(uint msg, IntPtr lParam)
    {
        if (_taskbarCreatedMsg != 0 && msg == _taskbarCreatedMsg && _hwnd != IntPtr.Zero)
        {
            // Explorer restarted: re-register the notification icon and restore its tooltip.
            _added = false;
            if (AddIcon())
            {
                UpdateStatus(_statusText);
            }
            return true;
        }

        if (msg != WM_TRAYICON) return false;
        var evt = (uint)(lParam.ToInt64() & 0xFFFF);
        if (evt == WM_LBUTTONDBLCLK)
        {
            _onShow();
            return true;
        }
        if (evt is WM_RBUTTONUP or WM_CONTEXTMENU)
        {
            ShowContextMenu();
            return true;
        }
        return false;
    }

    private void ShowContextMenu()
    {
        var menu = CreatePopupMenu();
        if (menu == IntPtr.Zero) return;
        try
        {
            AppendMenuW(menu, MF_STRING | MF_GRAYED, 0, TruncateTip($"Status: {_statusText}"));
            AppendMenuW(menu, MF_SEPARATOR, 0, null);
            AppendMenuW(menu, MF_STRING, CmdShow, "Show amirror");
            AppendMenuW(menu, MF_STRING, CmdQuit, "Quit");

            GetCursorPos(out var pt);
            SetForegroundWindow(_hwnd);
            var cmd = (int)TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY, pt.X, pt.Y, 0, _hwnd, IntPtr.Zero);
            // Microsoft KB135788: post WM_NULL after TrackPopupMenu so subsequent tray clicks do not dismiss immediately.
            PostMessageW(_hwnd, WM_NULL, IntPtr.Zero, IntPtr.Zero);
            if (cmd == CmdShow)
            {
                _onShow();
            }
            else if (cmd == CmdQuit)
            {
                _onQuit();
            }
        }
        finally
        {
            DestroyMenu(menu);
        }
    }

    public void Detach()
    {
        if (_added && _hwnd != IntPtr.Zero)
        {
            var data = new NOTIFYICONDATAW
            {
                cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
                hWnd = _hwnd,
                uID = 1,
            };
            _ = Shell_NotifyIconW(NIM_DELETE, ref data);
            _added = false;
        }
        _hwnd = IntPtr.Zero;
    }

    private static string TruncateTip(string value) =>
        value.Length <= 120 ? value : value[..117] + "...";

    public void Dispose() => Detach();
}
