using System.Text;

namespace Amirror.Windows.Core;

/// <summary>
/// Minimal zero-dependency ISO/IEC 18004 Byte-mode QR Code generator (Versions 1..10, ECC-M,
/// up to 213 UTF-8 bytes — covers the 200-char aMirror Helper pairing URL cap).
/// </summary>
public static class QrCodeEncoder
{
    private readonly record struct VersionSpec(
        int Version,
        int ByteCap,
        int EcPerBlock,
        int G1Blocks,
        int G1Data,
        int G2Blocks,
        int G2Data,
        int[] Align);

    // ISO/IEC 18004 Table 7 & Table 9 (ECC Level M, Byte mode) & Table E.1 (alignment centers).
    private static readonly VersionSpec[] Specs =
    [
        new(1, 14, 10, 1, 16, 0, 0, []),
        new(2, 26, 16, 1, 28, 0, 0, [6, 18]),
        new(3, 42, 26, 1, 44, 0, 0, [6, 22]),
        new(4, 62, 18, 2, 32, 0, 0, [6, 26]),
        new(5, 84, 24, 2, 43, 0, 0, [6, 30]),
        new(6, 106, 16, 4, 27, 0, 0, [6, 34]),
        new(7, 122, 18, 4, 31, 0, 0, [6, 22, 38]),
        new(8, 152, 22, 2, 38, 2, 39, [6, 24, 42]),
        new(9, 180, 22, 3, 36, 2, 37, [6, 26, 46]),
        new(10, 213, 26, 4, 43, 1, 44, [6, 28, 50]),
    ];

    public static bool[,] Encode(string text)
    {
        var payload = Encoding.UTF8.GetBytes(text);
        var spec = Specs.FirstOrDefault(s => payload.Length <= s.ByteCap);
        if (spec.Version == 0)
        {
            throw new ArgumentException($"QR payload ({payload.Length} bytes) exceeds Version 10 ECC-M capacity (213 bytes).");
        }

        var dataTotal = spec.G1Blocks * spec.G1Data + spec.G2Blocks * spec.G2Data;
        var bits = new List<bool>(dataTotal * 8);
        AppendBits(bits, 0b0100, 4); // Byte mode
        AppendBits(bits, payload.Length, spec.Version <= 9 ? 8 : 16);
        foreach (var b in payload) AppendBits(bits, b, 8);
        var maxBits = dataTotal * 8;
        AppendBits(bits, 0, Math.Min(4, maxBits - bits.Count));
        while (bits.Count % 8 != 0) bits.Add(false);
        var data = new byte[dataTotal];
        for (var i = 0; i < bits.Count / 8; i++)
        {
            byte v = 0;
            for (var b = 0; b < 8; b++) v = (byte)((v << 1) | (bits[i * 8 + b] ? 1 : 0));
            data[i] = v;
        }
        var pad = new byte[] { 0xEC, 0x11 };
        for (int i = bits.Count / 8, p = 0; i < dataTotal; i++, p++) data[i] = pad[p & 1];

        var interleaved = InterleaveWithEcc(data, spec);
        var size = spec.Version * 4 + 17;
        var modules = new bool[size, size];
        var func = new bool[size, size];
        DrawFunctionPatterns(modules, func, spec);
        PlaceData(modules, func, interleaved);

        var bestMask = 0;
        var bestPenalty = int.MaxValue;
        for (var m = 0; m < 8; m++)
        {
            var candidate = (bool[,])modules.Clone();
            ApplyMaskAndFormat(candidate, func, m);
            var pen = PenaltyScore(candidate);
            if (pen < bestPenalty) { bestPenalty = pen; bestMask = m; }
        }
        ApplyMaskAndFormat(modules, func, bestMask);
        return modules;
    }

    public static byte[] EncodeToPng(string text, int quietZone = 4, int scale = 6) =>
        PngEncoder.EncodeQrMatrixToPng(Encode(text), quietZone, scale);

    private static void AppendBits(List<bool> bits, int val, int count)
    {
        for (var i = count - 1; i >= 0; i--) bits.Add(((val >> i) & 1) != 0);
    }

    private static byte[] InterleaveWithEcc(byte[] data, VersionSpec s)
    {
        var blocks = new List<(byte[] Data, byte[] Ec)>(s.G1Blocks + s.G2Blocks);
        var gen = RsGenerator(s.EcPerBlock);
        var off = 0;
        for (var i = 0; i < s.G1Blocks; i++)
        {
            var blk = data.AsSpan(off, s.G1Data).ToArray();
            blocks.Add((blk, RsRemainder(blk, gen)));
            off += s.G1Data;
        }
        for (var i = 0; i < s.G2Blocks; i++)
        {
            var blk = data.AsSpan(off, s.G2Data).ToArray();
            blocks.Add((blk, RsRemainder(blk, gen)));
            off += s.G2Data;
        }
        var maxData = Math.Max(s.G1Data, s.G2Data);
        var outBytes = new List<byte>(data.Length + blocks.Count * s.EcPerBlock);
        for (var i = 0; i < maxData; i++)
        {
            foreach (var b in blocks) if (i < b.Data.Length) outBytes.Add(b.Data[i]);
        }
        for (var i = 0; i < s.EcPerBlock; i++)
        {
            foreach (var b in blocks) outBytes.Add(b.Ec[i]);
        }
        return [.. outBytes];
    }

    private static byte GfMul(byte x, byte y)
    {
        int z = 0;
        for (var i = 7; i >= 0; i--)
        {
            z = (z << 1) ^ ((z >> 7) * 0x11D);
            z ^= ((y >> i) & 1) * x;
        }
        return (byte)z;
    }

    private static byte[] RsGenerator(int degree)
    {
        var res = new byte[degree];
        res[degree - 1] = 1;
        byte root = 1;
        for (var i = 0; i < degree; i++)
        {
            for (var j = 0; j < degree; j++)
            {
                res[j] = GfMul(res[j], root);
                if (j + 1 < degree) res[j] ^= res[j + 1];
            }
            root = GfMul(root, 0x02);
        }
        return res;
    }

    private static byte[] RsRemainder(byte[] data, byte[] gen)
    {
        var rem = new byte[gen.Length];
        foreach (var b in data)
        {
            var factor = (byte)(b ^ rem[0]);
            Array.Copy(rem, 1, rem, 0, rem.Length - 1);
            rem[^1] = 0;
            for (var i = 0; i < gen.Length; i++) rem[i] ^= GfMul(gen[i], factor);
        }
        return rem;
    }

    private static void SetFunc(bool[,] m, bool[,] f, int x, int y, bool dark)
    {
        m[y, x] = dark;
        f[y, x] = true;
    }

    private static void DrawFunctionPatterns(bool[,] m, bool[,] f, VersionSpec s)
    {
        var n = m.GetLength(0);
        // Timing patterns
        for (var i = 0; i < n; i++)
        {
            SetFunc(m, f, 6, i, i % 2 == 0);
            SetFunc(m, f, i, 6, i % 2 == 0);
        }
        // Finder patterns + separators
        DrawFinder(m, f, 3, 3);
        DrawFinder(m, f, n - 4, 3);
        DrawFinder(m, f, 3, n - 4);
        // Alignment patterns
        foreach (var cy in s.Align)
        {
            foreach (var cx in s.Align)
            {
                if ((cx == 6 && cy == 6) || (cx == 6 && cy == n - 7) || (cx == n - 7 && cy == 6)) continue;
                for (var dy = -2; dy <= 2; dy++)
                {
                    for (var dx = -2; dx <= 2; dx++)
                    {
                        var d = Math.Max(Math.Abs(dx), Math.Abs(dy));
                        SetFunc(m, f, cx + dx, cy + dy, d != 1);
                    }
                }
            }
        }
        // Reserve format info strips + dark module
        for (var i = 0; i <= 5; i++) SetFunc(m, f, 8, i, false);
        SetFunc(m, f, 8, 7, false);
        SetFunc(m, f, 8, 8, false);
        SetFunc(m, f, 7, 8, false);
        for (var i = 9; i < 15; i++) SetFunc(m, f, 14 - i, 8, false);
        for (var i = 0; i < 8; i++) SetFunc(m, f, n - 1 - i, 8, false);
        for (var i = 8; i < 15; i++) SetFunc(m, f, 8, n - 15 + i, false);
        SetFunc(m, f, 8, n - 8, true);

        if (s.Version >= 7)
        {
            var rem = s.Version;
            for (var i = 0; i < 12; i++) rem = (rem << 1) ^ ((rem >> 11) * 0x1F25);
            var bits = (s.Version << 12) | rem;
            for (var i = 0; i < 18; i++)
            {
                var dark = ((bits >> i) & 1) != 0;
                var a = n - 11 + i % 3;
                var b = i / 3;
                SetFunc(m, f, a, b, dark);
                SetFunc(m, f, b, a, dark);
            }
        }
    }

    private static void DrawFinder(bool[,] m, bool[,] f, int cx, int cy)
    {
        var n = m.GetLength(0);
        for (var dy = -4; dy <= 4; dy++)
        {
            for (var dx = -4; dx <= 4; dx++)
            {
                var x = cx + dx;
                var y = cy + dy;
                if (x < 0 || y < 0 || x >= n || y >= n) continue;
                var d = Math.Max(Math.Abs(dx), Math.Abs(dy));
                SetFunc(m, f, x, y, d != 2 && d != 4);
            }
        }
    }

    private static void PlaceData(bool[,] m, bool[,] f, byte[] data)
    {
        var n = m.GetLength(0);
        var i = 0;
        var bitCount = data.Length * 8;
        for (var right = n - 1; right >= 1; right -= 2)
        {
            if (right == 6) right = 5;
            for (var vert = 0; vert < n; vert++)
            {
                for (var j = 0; j < 2; j++)
                {
                    var x = right - j;
                    var upward = ((right + 1) & 2) == 0;
                    var y = upward ? n - 1 - vert : vert;
                    if (!f[y, x] && i < bitCount)
                    {
                        m[y, x] = ((data[i >> 3] >> (7 - (i & 7))) & 1) != 0;
                        i++;
                    }
                }
            }
        }
    }

    private static void ApplyMaskAndFormat(bool[,] m, bool[,] f, int mask)
    {
        var n = m.GetLength(0);
        for (var y = 0; y < n; y++)
        {
            for (var x = 0; x < n; x++)
            {
                if (f[y, x]) continue;
                var inv = mask switch
                {
                    0 => (x + y) % 2 == 0,
                    1 => y % 2 == 0,
                    2 => x % 3 == 0,
                    3 => (x + y) % 3 == 0,
                    4 => (x / 3 + y / 2) % 2 == 0,
                    5 => x * y % 2 + x * y % 3 == 0,
                    6 => (x * y % 2 + x * y % 3) % 2 == 0,
                    7 => ((x + y) % 2 + x * y % 3) % 2 == 0,
                    _ => false,
                };
                if (inv) m[y, x] = !m[y, x];
            }
        }
        // ECC Level M = 00 (format bits data = (0b00 << 3) | mask)
        var data = mask;
        var rem = data;
        for (var i = 0; i < 10; i++) rem = (rem << 1) ^ ((rem >> 9) * 0x537);
        var bits = ((data << 10) | rem) ^ 0x5412;
        for (var i = 0; i <= 5; i++) m[i, 8] = ((bits >> i) & 1) != 0;
        m[7, 8] = ((bits >> 6) & 1) != 0;
        m[8, 8] = ((bits >> 7) & 1) != 0;
        m[8, 7] = ((bits >> 8) & 1) != 0;
        for (var i = 9; i < 15; i++) m[8, 14 - i] = ((bits >> i) & 1) != 0;
        for (var i = 0; i < 8; i++) m[8, n - 1 - i] = ((bits >> i) & 1) != 0;
        for (var i = 8; i < 15; i++) m[n - 15 + i, 8] = ((bits >> i) & 1) != 0;
        m[n - 8, 8] = true;
    }

    private static int PenaltyScore(bool[,] m)
    {
        var n = m.GetLength(0);
        var score = 0;
        for (var y = 0; y < n; y++)
        {
            var run = 1;
            for (var x = 1; x < n; x++)
            {
                if (m[y, x] == m[y, x - 1]) { if (++run == 5) score += 3; else if (run > 5) score++; }
                else run = 1;
            }
        }
        for (var x = 0; x < n; x++)
        {
            var run = 1;
            for (var y = 1; y < n; y++)
            {
                if (m[y, x] == m[y - 1, x]) { if (++run == 5) score += 3; else if (run > 5) score++; }
                else run = 1;
            }
        }
        for (var y = 0; y < n - 1; y++)
        {
            for (var x = 0; x < n - 1; x++)
            {
                var c = m[y, x];
                if (c == m[y, x + 1] && c == m[y + 1, x] && c == m[y + 1, x + 1]) score += 3;
            }
        }
        return score;
    }
}
