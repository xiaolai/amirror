using System.IO.Compression;

namespace Amirror.Windows.Core;

/// <summary>
/// Zero-dependency PNG encoder using .NET 9 inbox ZLibStream + CRC32.
/// Works identically in WinUI 3 runtime and headless xUnit tests.
/// </summary>
public static class PngEncoder
{
    private static readonly byte[] Signature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

    private static readonly uint[] CrcTable = BuildCrcTable();

    private static uint[] BuildCrcTable()
    {
        var table = new uint[256];
        for (uint i = 0; i < 256; i++)
        {
            var c = i;
            for (var k = 0; k < 8; k++)
            {
                c = (c & 1) != 0 ? 0xEDB88320u ^ (c >> 1) : c >> 1;
            }
            table[i] = c;
        }
        return table;
    }

    public static byte[] EncodeBgraToPng(uint width, uint height, int strideBytes, byte[] bgraPixels)
    {
        if (width == 0 || height == 0 || strideBytes < checked((int)(width * 4)))
        {
            throw new ArgumentException("Invalid BGRA frame dimensions or stride.");
        }
        var required = checked((long)strideBytes * height);
        if (bgraPixels.Length < required)
        {
            throw new ArgumentException("BGRA pixel buffer is smaller than stride * height.");
        }

        var rowLen = checked((int)(1 + width * 4));
        var raw = new byte[checked(rowLen * (int)height)];
        for (var y = 0; y < (int)height; y++)
        {
            var dst = y * rowLen;
            raw[dst] = 0; // filter: None
            var src = y * strideBytes;
            for (var x = 0; x < (int)width; x++)
            {
                var si = src + x * 4;
                var di = dst + 1 + x * 4;
                raw[di] = bgraPixels[si + 2];     // R
                raw[di + 1] = bgraPixels[si + 1]; // G
                raw[di + 2] = bgraPixels[si];     // B
                raw[di + 3] = bgraPixels[si + 3]; // A
            }
        }
        return EncodeRgbaRaw(width, height, raw);
    }

    public static byte[] EncodeQrMatrixToPng(bool[,] modules, int quietZone = 4, int scale = 6)
    {
        var n = modules.GetLength(0);
        if (n <= 0 || modules.GetLength(1) != n || quietZone < 0 || scale <= 0)
        {
            throw new ArgumentException("Invalid QR matrix dimensions.");
        }
        var size = (n + quietZone * 2) * scale;
        var rowLen = 1 + size * 4;
        var raw = new byte[rowLen * size];
        for (var y = 0; y < size; y++)
        {
            var dst = y * rowLen;
            raw[dst] = 0;
            var my = (y / scale) - quietZone;
            for (var x = 0; x < size; x++)
            {
                var mx = (x / scale) - quietZone;
                var dark = mx >= 0 && my >= 0 && mx < n && my < n && modules[my, mx];
                var v = dark ? (byte)0x00 : (byte)0xFF;
                var di = dst + 1 + x * 4;
                raw[di] = v;
                raw[di + 1] = v;
                raw[di + 2] = v;
                raw[di + 3] = 0xFF;
            }
        }
        return EncodeRgbaRaw((uint)size, (uint)size, raw);
    }

    private static byte[] EncodeRgbaRaw(uint width, uint height, byte[] raw)
    {
        using var idat = new MemoryStream();
        using (var zlib = new ZLibStream(idat, CompressionLevel.Fastest, leaveOpen: true))
        {
            zlib.Write(raw, 0, raw.Length);
        }
        using var ms = new MemoryStream();
        ms.Write(Signature);

        var ihdr = new byte[13];
        WriteBeU32(ihdr, 0, width);
        WriteBeU32(ihdr, 4, height);
        ihdr[8] = 8; // bit depth
        ihdr[9] = 6; // RGBA
        ihdr[10] = 0;
        ihdr[11] = 0;
        ihdr[12] = 0;
        WriteChunk(ms, "IHDR"u8, ihdr);
        WriteChunk(ms, "IDAT"u8, idat.ToArray());
        WriteChunk(ms, "IEND"u8, []);
        return ms.ToArray();
    }

    private static void WriteChunk(Stream s, ReadOnlySpan<byte> type, ReadOnlySpan<byte> data)
    {
        Span<byte> len = stackalloc byte[4];
        WriteBeU32(len, 0, (uint)data.Length);
        s.Write(len);
        s.Write(type);
        s.Write(data);

        var crc = 0xFFFFFFFFu;
        foreach (var b in type) crc = CrcTable[(crc ^ b) & 0xFF] ^ (crc >> 8);
        foreach (var b in data) crc = CrcTable[(crc ^ b) & 0xFF] ^ (crc >> 8);
        crc ^= 0xFFFFFFFFu;
        Span<byte> crcBuf = stackalloc byte[4];
        WriteBeU32(crcBuf, 0, crc);
        s.Write(crcBuf);
    }

    private static void WriteBeU32(Span<byte> dst, int off, uint value)
    {
        dst[off] = (byte)(value >> 24);
        dst[off + 1] = (byte)(value >> 16);
        dst[off + 2] = (byte)(value >> 8);
        dst[off + 3] = (byte)value;
    }
}
