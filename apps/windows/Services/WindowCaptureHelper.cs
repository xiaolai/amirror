using System.IO.Compression;
using System.Runtime.InteropServices;

namespace Amirror.Windows.Services;

/// <summary>
/// Captures the live rendered WinUI 3 window to a PNG file via `PrintWindow(PW_RENDERFULLCONTENT)`
/// when explicitly invoked with `--screenshot &lt;path&gt;` for remote visual verification.
/// </summary>
public static partial class WindowCaptureHelper
{
    private const uint PW_RENDERFULLCONTENT = 0x00000002;
    private const uint DIB_RGB_COLORS = 0;
    private const int BI_RGB = 0;

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT
    {
        public int Left, Top, Right, Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BITMAPINFOHEADER
    {
        public uint biSize;
        public int biWidth;
        public int biHeight;
        public ushort biPlanes;
        public ushort biBitCount;
        public uint biCompression;
        public uint biSizeImage;
        public int biXPelsPerMeter;
        public int biYPelsPerMeter;
        public uint biClrUsed;
        public uint biClrImportant;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BITMAPINFO
    {
        public BITMAPINFOHEADER bmiHeader;
        public uint bmiColors;
    }

    [DllImport("User32.dll")] private static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
    [DllImport("User32.dll")] private static extern IntPtr GetDC(IntPtr hWnd);
    [DllImport("User32.dll")] private static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
    [DllImport("User32.dll")] private static extern bool PrintWindow(IntPtr hWnd, IntPtr hdcBlt, uint nFlags);
    [DllImport("Gdi32.dll")] private static extern IntPtr CreateCompatibleDC(IntPtr hdc);
    [DllImport("Gdi32.dll")] private static extern bool DeleteDC(IntPtr hdc);
    [DllImport("Gdi32.dll")] private static extern IntPtr CreateCompatibleBitmap(IntPtr hdc, int cx, int cy);
    [DllImport("Gdi32.dll")] private static extern IntPtr SelectObject(IntPtr hdc, IntPtr h);
    [DllImport("Gdi32.dll")] private static extern bool DeleteObject(IntPtr ho);
    [DllImport("Gdi32.dll")] private static extern int GetDIBits(IntPtr hdc, IntPtr hbm, uint start, uint cLines, byte[] lpvBits, ref BITMAPINFO lpbmi, uint usage);

    public static bool CaptureWindowToPng(IntPtr hwnd, string outputPath)
    {
        if (hwnd == IntPtr.Zero || !GetWindowRect(hwnd, out var rect))
        {
            return false;
        }

        var w = Math.Max(1, rect.Right - rect.Left);
        var h = Math.Max(1, rect.Bottom - rect.Top);
        var screenDc = GetDC(IntPtr.Zero);
        if (screenDc == IntPtr.Zero) return false;

        IntPtr memDc = IntPtr.Zero, bmp = IntPtr.Zero, old = IntPtr.Zero;
        try
        {
            memDc = CreateCompatibleDC(screenDc);
            bmp = CreateCompatibleBitmap(screenDc, w, h);
            old = SelectObject(memDc, bmp);

            if (!PrintWindow(hwnd, memDc, PW_RENDERFULLCONTENT))
            {
                return false;
            }

            // Win32 GDI contract: bitmap must not be selected into any DC during GetDIBits.
            SelectObject(memDc, old);
            old = IntPtr.Zero;

            var bi = new BITMAPINFO
            {
                bmiHeader = new BITMAPINFOHEADER
                {
                    biSize = (uint)Marshal.SizeOf<BITMAPINFOHEADER>(),
                    biWidth = w,
                    biHeight = -h, // top-down
                    biPlanes = 1,
                    biBitCount = 32,
                    biCompression = BI_RGB,
                    biSizeImage = (uint)(w * h * 4),
                },
            };
            var bgra = new byte[w * h * 4];
            if (GetDIBits(memDc, bmp, 0, (uint)h, bgra, ref bi, DIB_RGB_COLORS) == 0)
            {
                return false;
            }

            var dir = Path.GetDirectoryName(outputPath);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }
            WritePngFromBgra(outputPath, w, h, bgra);
            return File.Exists(outputPath);
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"ERROR: WindowCaptureHelper failed: {ex.Message}");
            return false;
        }
        finally
        {
            if (old != IntPtr.Zero && memDc != IntPtr.Zero) SelectObject(memDc, old);
            if (bmp != IntPtr.Zero) DeleteObject(bmp);
            if (memDc != IntPtr.Zero) DeleteDC(memDc);
            ReleaseDC(IntPtr.Zero, screenDc);
        }
    }

    private static void WritePngFromBgra(string path, int width, int height, byte[] bgra)
    {
        var scanlines = new byte[height * (1 + width * 4)];
        for (var y = 0; y < height; y++)
        {
            var rowDst = y * (1 + width * 4);
            scanlines[rowDst] = 0; // filter None
            for (var x = 0; x < width; x++)
            {
                var src = (y * width + x) * 4;
                var dst = rowDst + 1 + x * 4;
                scanlines[dst + 0] = bgra[src + 2]; // R
                scanlines[dst + 1] = bgra[src + 1]; // G
                scanlines[dst + 2] = bgra[src + 0]; // B
                scanlines[dst + 3] = 255;           // A
            }
        }

        using var idatMs = new MemoryStream();
        using (var zlib = new ZLibStream(idatMs, CompressionLevel.Fastest, leaveOpen: true))
        {
            zlib.Write(scanlines, 0, scanlines.Length);
        }

        using var fs = File.Create(path);
        ReadOnlySpan<byte> sig = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
        fs.Write(sig);

        var ihdr = new byte[13];
        WriteBeInt32(ihdr, 0, width);
        WriteBeInt32(ihdr, 4, height);
        ihdr[8] = 8; // bit depth
        ihdr[9] = 6; // RGBA
        WriteChunk(fs, "IHDR"u8, ihdr);
        WriteChunk(fs, "IDAT"u8, idatMs.ToArray());
        WriteChunk(fs, "IEND"u8, []);
    }

    private static void WriteBeInt32(byte[] buf, int offset, int value)
    {
        buf[offset + 0] = (byte)((value >> 24) & 0xFF);
        buf[offset + 1] = (byte)((value >> 16) & 0xFF);
        buf[offset + 2] = (byte)((value >> 8) & 0xFF);
        buf[offset + 3] = (byte)(value & 0xFF);
    }

    private static void WriteChunk(Stream s, ReadOnlySpan<byte> type, ReadOnlySpan<byte> data)
    {
        Span<byte> lenBuf = stackalloc byte[4];
        lenBuf[0] = (byte)((data.Length >> 24) & 0xFF);
        lenBuf[1] = (byte)((data.Length >> 16) & 0xFF);
        lenBuf[2] = (byte)((data.Length >> 8) & 0xFF);
        lenBuf[3] = (byte)(data.Length & 0xFF);
        s.Write(lenBuf);
        s.Write(type);
        s.Write(data);

        var crc = 0xFFFFFFFFu;
        crc = UpdateCrc(crc, type);
        crc = UpdateCrc(crc, data);
        crc ^= 0xFFFFFFFFu;
        Span<byte> crcBuf = stackalloc byte[4];
        crcBuf[0] = (byte)((crc >> 24) & 0xFF);
        crcBuf[1] = (byte)((crc >> 16) & 0xFF);
        crcBuf[2] = (byte)((crc >> 8) & 0xFF);
        crcBuf[3] = (byte)(crc & 0xFF);
        s.Write(crcBuf);
    }

    private static uint UpdateCrc(uint crc, ReadOnlySpan<byte> bytes)
    {
        foreach (var b in bytes)
        {
            crc ^= b;
            for (var i = 0; i < 8; i++)
            {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320u : (crc >> 1);
            }
        }
        return crc;
    }
}
