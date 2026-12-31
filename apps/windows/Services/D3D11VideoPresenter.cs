using System.Runtime.InteropServices;
using Amirror.Windows.Core;
using Microsoft.UI.Xaml.Controls;
using WinRT;

namespace Amirror.Windows.Services;

/// <summary>
/// D3D11 + DXGI composition SwapChainPanel presenter using CPU-upload `ID3D11Texture2D`
/// (`UpdateSubresource` -> `CopyResource` -> `Present`) so VirtIO GPU on Windows 11 ARM64
/// renders reliably without D3D11VA hardware decode assumptions.
/// </summary>
public sealed unsafe class D3D11VideoPresenter : IDisposable
{
    private const uint D3D_DRIVER_TYPE_HARDWARE = 1;
    private const uint D3D_DRIVER_TYPE_WARP = 5;
    private const uint D3D11_CREATE_DEVICE_BGRA_SUPPORT = 0x20;
    private const uint D3D11_SDK_VERSION = 7;

    private const uint DXGI_FORMAT_B8G8R8A8_UNORM = 87;
    private const uint DXGI_USAGE_RENDER_TARGET_OUTPUT = 0x20;
    private const uint DXGI_SCALING_STRETCH = 0;
    private const uint DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL = 3;
    private const uint DXGI_ALPHA_MODE_IGNORE = 3;

    private const uint D3D11_USAGE_DEFAULT = 0;
    private const uint D3D11_BIND_SHADER_RESOURCE = 0x8;
    private const uint D3D11_BIND_RENDER_TARGET = 0x20;
    private const int DXGI_ERROR_DEVICE_REMOVED = unchecked((int)0x887A0005);
    private const int DXGI_ERROR_DEVICE_RESET = unchecked((int)0x887A0007);

    private static readonly Guid IID_IDXGIDevice = new("54ec77fa-1377-44e6-8c32-88fd5f44c84c");
    private static readonly Guid IID_IDXGIFactory2 = new("50c83a1c-e072-4c48-87b0-3630fa36a6d0");
    private static readonly Guid IID_IDXGISwapChain2 = new("a8be2ac4-199f-4946-b331-79599fb98de7");
    private static readonly Guid IID_ID3D11Texture2D = new("6f15aaf2-d208-4e89-9ab4-489535d34f9c");
    private static readonly Guid IID_ISwapChainPanelNative = new("63aad0b8-7c24-40ff-85a8-640d944cc325");

    [StructLayout(LayoutKind.Sequential)]
    private struct DXGI_MATRIX_3X2_F
    {
        public float M11;
        public float M12;
        public float M21;
        public float M22;
        public float M31;
        public float M32;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DXGI_SAMPLE_DESC
    {
        public uint Count;
        public uint Quality;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DXGI_SWAP_CHAIN_DESC1
    {
        public uint Width;
        public uint Height;
        public uint Format;
        public int Stereo;
        public DXGI_SAMPLE_DESC SampleDesc;
        public uint BufferUsage;
        public uint BufferCount;
        public uint Scaling;
        public uint SwapEffect;
        public uint AlphaMode;
        public uint Flags;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct D3D11_TEXTURE2D_DESC
    {
        public uint Width;
        public uint Height;
        public uint MipLevels;
        public uint ArraySize;
        public uint Format;
        public DXGI_SAMPLE_DESC SampleDesc;
        public uint Usage;
        public uint BindFlags;
        public uint CPUAccessFlags;
        public uint MiscFlags;
    }

    [DllImport("d3d11.dll")]
    private static extern int D3D11CreateDevice(
        IntPtr pAdapter,
        uint driverType,
        IntPtr software,
        uint flags,
        uint* pFeatureLevels,
        uint featureLevels,
        uint sdkVersion,
        out IntPtr ppDevice,
        out uint pFeatureLevel,
        out IntPtr ppImmediateContext);

    private readonly object _gate = new();
    private SwapChainPanel? _panel;
    private IntPtr _device;
    private IntPtr _context;
    private IntPtr _swapChain;
    private IntPtr _uploadTexture;
    private uint _textureWidth;
    private uint _textureHeight;
    private double _targetDipWidth;
    private double _targetDipHeight;
    private bool _disposed;

    public bool IsInitialized => _device != IntPtr.Zero && _swapChain != IntPtr.Zero;
    public bool UsingWarpFallback { get; private set; }
    public string StatusSummary { get; private set; } = "D3D11 presenter idle";
    public uint FrameWidth => _textureWidth;
    public uint FrameHeight => _textureHeight;

    public bool Attach(SwapChainPanel panel, out string status)
    {
        lock (_gate)
        {
            if (_disposed)
            {
                status = "Presenter disposed";
                return false;
            }
            _panel = panel;
            if (!EnsureDevice(out status))
            {
                return false;
            }
            status = StatusSummary;
            return true;
        }
    }

    public void UpdateDisplayTransform(double targetDipWidth, double targetDipHeight)
    {
        lock (_gate)
        {
            if (targetDipWidth > 0 && targetDipHeight > 0)
            {
                _targetDipWidth = targetDipWidth;
                _targetDipHeight = targetDipHeight;
            }
            ApplyDisplayTransformLocked();
        }
    }

    private void ApplyDisplayTransformLocked()
    {
        if (_disposed || _swapChain == IntPtr.Zero || _textureWidth == 0 || _textureHeight == 0)
        {
            return;
        }
        if (_targetDipWidth <= 0 || _targetDipHeight <= 0)
        {
            return;
        }

        if (QueryInterface(_swapChain, IID_IDXGISwapChain2, out var sc2) >= 0 && sc2 != IntPtr.Zero)
        {
            try
            {
                var matrix = new DXGI_MATRIX_3X2_F
                {
                    M11 = (float)(_targetDipWidth / _textureWidth),
                    M22 = (float)(_targetDipHeight / _textureHeight),
                };
                _ = SetMatrixTransform(sc2, &matrix);
            }
            finally
            {
                ReleaseCom(ref sc2);
            }
        }
    }

    public bool PresentBgra(DecodedVideoFrame frame, out string? error)
    {
        return PresentBgra(frame.BgraPixels, frame.Width, frame.Height, frame.StrideBytes, out error);
    }

    public bool PresentBgra(ReadOnlySpan<byte> bgra, uint width, uint height, int strideBytes, out string? error)
    {
        lock (_gate)
        {
            error = null;
            if (_disposed || _panel is null)
            {
                error = "Presenter not attached";
                return false;
            }
            if (width == 0 || height == 0 || bgra.Length < (long)strideBytes * height)
            {
                error = "Invalid BGRA frame buffer";
                return false;
            }

            if (!EnsureDevice(out var devErr))
            {
                error = devErr;
                return false;
            }

            if (!EnsureSwapChainAndTexture(width, height, out var scErr))
            {
                error = scErr;
                return false;
            }

            fixed (byte* pData = bgra)
            {
                UpdateSubresource(_context, _uploadTexture, 0, IntPtr.Zero, (IntPtr)pData, (uint)strideBytes, 0);
            }

            var bufHr = GetSwapChainBuffer(_swapChain, 0, IID_ID3D11Texture2D, out var backBuffer);
            if (bufHr < 0 || backBuffer == IntPtr.Zero)
            {
                if (IsDeviceLost(bufHr))
                {
                    ResetGraphicsResourcesLocked();
                    error = $"D3D11 device lost (0x{bufHr:X8}); resetting for next frame";
                }
                else
                {
                    error = $"SwapChain GetBuffer failed (0x{bufHr:X8})";
                }
                return false;
            }

            try
            {
                CopyResource(_context, backBuffer, _uploadTexture);
            }
            finally
            {
                ReleaseCom(ref backBuffer);
            }

            ApplyDisplayTransformLocked();
            var presentHr = PresentSwapChain(_swapChain, 0, 0);
            if (presentHr < 0)
            {
                if (IsDeviceLost(presentHr))
                {
                    ResetGraphicsResourcesLocked();
                    error = $"D3D11 device lost (0x{presentHr:X8}); resetting for next frame";
                }
                else
                {
                    error = $"SwapChain Present failed (0x{presentHr:X8})";
                }
                return false;
            }

            var backend = UsingWarpFallback ? "WARP" : "Hardware";
            StatusSummary = $"D3D11 {backend} CPU-upload ({width}x{height})";
            return true;
        }
    }

    private static bool IsDeviceLost(int hr) =>
        hr is DXGI_ERROR_DEVICE_REMOVED or DXGI_ERROR_DEVICE_RESET;

    private void ResetGraphicsResourcesLocked()
    {
        if (_panel is not null)
        {
            try
            {
                var objPtr = ((IWinRTObject)_panel).NativeObject.ThisPtr;
                if (QueryInterface(objPtr, IID_ISwapChainPanelNative, out var panelNative) >= 0 && panelNative != IntPtr.Zero)
                {
                    SetSwapChain(panelNative, IntPtr.Zero);
                    ReleaseCom(ref panelNative);
                }
            }
            catch
            {
                // Best-effort detach during device loss.
            }
        }
        ReleaseCom(ref _uploadTexture);
        ReleaseCom(ref _swapChain);
        ReleaseCom(ref _context);
        ReleaseCom(ref _device);
        _textureWidth = 0;
        _textureHeight = 0;
        StatusSummary = "D3D11 device reset — awaiting next frame";
    }

    private bool EnsureDevice(out string status)
    {
        if (_device != IntPtr.Zero && _context != IntPtr.Zero)
        {
            status = StatusSummary;
            return true;
        }

        uint[] levels = [0xB100, 0xB000, 0xA100, 0xA000, 0x9300, 0x9100];
        fixed (uint* pLevels = levels)
        {
            var hr = D3D11CreateDevice(
                IntPtr.Zero,
                D3D_DRIVER_TYPE_HARDWARE,
                IntPtr.Zero,
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                pLevels,
                (uint)levels.Length,
                D3D11_SDK_VERSION,
                out _device,
                out _,
                out _context);

            if (hr >= 0 && _device != IntPtr.Zero)
            {
                UsingWarpFallback = false;
                status = StatusSummary = "D3D11 Hardware device ready";
                return true;
            }

            hr = D3D11CreateDevice(
                IntPtr.Zero,
                D3D_DRIVER_TYPE_WARP,
                IntPtr.Zero,
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                pLevels,
                (uint)levels.Length,
                D3D11_SDK_VERSION,
                out _device,
                out _,
                out _context);

            if (hr >= 0 && _device != IntPtr.Zero)
            {
                UsingWarpFallback = true;
                status = StatusSummary = "D3D11 WARP fallback ready";
                return true;
            }

            status = StatusSummary = $"D3D11CreateDevice failed (0x{hr:X8})";
            return false;
        }
    }

    private bool EnsureSwapChainAndTexture(uint width, uint height, out string error)
    {
        if (_swapChain != IntPtr.Zero && _uploadTexture != IntPtr.Zero &&
            _textureWidth == width && _textureHeight == height)
        {
            error = string.Empty;
            return true;
        }

        if (_swapChain == IntPtr.Zero)
        {
            if (!CreateCompositionSwapChain(width, height, out error))
            {
                return false;
            }
        }
        else
        {
            var resizeHr = ResizeSwapChainBuffers(_swapChain, 2, width, height, DXGI_FORMAT_B8G8R8A8_UNORM, 0);
            if (resizeHr < 0)
            {
                ReleaseCom(ref _swapChain);
                if (!CreateCompositionSwapChain(width, height, out error))
                {
                    return false;
                }
            }
        }

        ReleaseCom(ref _uploadTexture);
        var desc = new D3D11_TEXTURE2D_DESC
        {
            Width = width,
            Height = height,
            MipLevels = 1,
            ArraySize = 1,
            Format = DXGI_FORMAT_B8G8R8A8_UNORM,
            SampleDesc = new DXGI_SAMPLE_DESC { Count = 1, Quality = 0 },
            Usage = D3D11_USAGE_DEFAULT,
            BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET,
            CPUAccessFlags = 0,
            MiscFlags = 0,
        };

        var texHr = CreateTexture2D(_device, &desc, IntPtr.Zero, out _uploadTexture);
        if (texHr < 0 || _uploadTexture == IntPtr.Zero)
        {
            error = $"CreateTexture2D failed (0x{texHr:X8})";
            return false;
        }

        _textureWidth = width;
        _textureHeight = height;
        error = string.Empty;
        return true;
    }

    private bool CreateCompositionSwapChain(uint width, uint height, out string error)
    {
        IntPtr dxgiDevice = IntPtr.Zero;
        IntPtr adapter = IntPtr.Zero;
        IntPtr factory2 = IntPtr.Zero;
        IntPtr panelNative = IntPtr.Zero;
        try
        {
            var hr = QueryInterface(_device, IID_IDXGIDevice, out dxgiDevice);
            if (hr < 0 || dxgiDevice == IntPtr.Zero)
            {
                error = $"QI IDXGIDevice failed (0x{hr:X8})";
                return false;
            }

            hr = GetAdapter(dxgiDevice, out adapter);
            if (hr < 0 || adapter == IntPtr.Zero)
            {
                error = $"IDXGIDevice::GetAdapter failed (0x{hr:X8})";
                return false;
            }

            hr = GetParent(adapter, IID_IDXGIFactory2, out factory2);
            if (hr < 0 || factory2 == IntPtr.Zero)
            {
                error = $"IDXGIAdapter::GetParent(IDXGIFactory2) failed (0x{hr:X8})";
                return false;
            }

            var scDesc = new DXGI_SWAP_CHAIN_DESC1
            {
                Width = width,
                Height = height,
                Format = DXGI_FORMAT_B8G8R8A8_UNORM,
                Stereo = 0,
                SampleDesc = new DXGI_SAMPLE_DESC { Count = 1, Quality = 0 },
                BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT,
                BufferCount = 2,
                Scaling = DXGI_SCALING_STRETCH,
                SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL,
                AlphaMode = DXGI_ALPHA_MODE_IGNORE,
                Flags = 0,
            };

            hr = CreateSwapChainForComposition(factory2, _device, &scDesc, IntPtr.Zero, out _swapChain);
            if (hr < 0 || _swapChain == IntPtr.Zero)
            {
                error = $"CreateSwapChainForComposition failed (0x{hr:X8})";
                return false;
            }

            var objPtr = ((IWinRTObject)_panel!).NativeObject.ThisPtr;
            hr = QueryInterface(objPtr, IID_ISwapChainPanelNative, out panelNative);
            if (hr < 0 || panelNative == IntPtr.Zero)
            {
                ReleaseCom(ref _swapChain);
                error = $"QI ISwapChainPanelNative failed (0x{hr:X8})";
                return false;
            }

            hr = SetSwapChain(panelNative, _swapChain);
            if (hr < 0)
            {
                ReleaseCom(ref _swapChain);
                error = $"ISwapChainPanelNative::SetSwapChain failed (0x{hr:X8})";
                return false;
            }

            error = string.Empty;
            return true;
        }
        finally
        {
            ReleaseCom(ref panelNative);
            ReleaseCom(ref factory2);
            ReleaseCom(ref adapter);
            ReleaseCom(ref dxgiDevice);
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            if (_panel is not null)
            {
                try
                {
                    var objPtr = ((IWinRTObject)_panel).NativeObject.ThisPtr;
                    if (QueryInterface(objPtr, IID_ISwapChainPanelNative, out var panelNative) >= 0 && panelNative != IntPtr.Zero)
                    {
                        SetSwapChain(panelNative, IntPtr.Zero);
                        ReleaseCom(ref panelNative);
                    }
                }
                catch
                {
                    // Ignore teardown races during window close.
                }
                _panel = null;
            }
            ReleaseCom(ref _uploadTexture);
            ReleaseCom(ref _swapChain);
            ReleaseCom(ref _context);
            ReleaseCom(ref _device);
        }
    }

    // ---- COM Vtable Helpers ----
    private static IntPtr Slot(IntPtr obj, int index) => (*(IntPtr**)obj)[index];

    private static int QueryInterface(IntPtr obj, in Guid riid, out IntPtr ppv)
    {
        fixed (Guid* pRiid = &riid)
        fixed (IntPtr* pOut = &ppv)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, Guid*, IntPtr*, int>)Slot(obj, 0);
            return fn(obj, pRiid, pOut);
        }
    }

    private static void ReleaseCom(ref IntPtr obj)
    {
        if (obj == IntPtr.Zero) return;
        var ptr = obj;
        obj = IntPtr.Zero;
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint>)Slot(ptr, 2);
        fn(ptr);
    }

    private static int GetAdapter(IntPtr dxgiDevice, out IntPtr adapter)
    {
        fixed (IntPtr* pOut = &adapter)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, IntPtr*, int>)Slot(dxgiDevice, 7);
            return fn(dxgiDevice, pOut);
        }
    }

    private static int GetParent(IntPtr dxgiObject, in Guid riid, out IntPtr parent)
    {
        fixed (Guid* pRiid = &riid)
        fixed (IntPtr* pOut = &parent)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, Guid*, IntPtr*, int>)Slot(dxgiObject, 6);
            return fn(dxgiObject, pRiid, pOut);
        }
    }

    private static int CreateSwapChainForComposition(
        IntPtr factory2,
        IntPtr device,
        DXGI_SWAP_CHAIN_DESC1* desc,
        IntPtr restrictToOutput,
        out IntPtr swapChain)
    {
        fixed (IntPtr* pOut = &swapChain)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, IntPtr, DXGI_SWAP_CHAIN_DESC1*, IntPtr, IntPtr*, int>)Slot(factory2, 24);
            return fn(factory2, device, desc, restrictToOutput, pOut);
        }
    }

    private static int SetSwapChain(IntPtr panelNative, IntPtr swapChain)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, IntPtr, int>)Slot(panelNative, 3);
        return fn(panelNative, swapChain);
    }

    private static int PresentSwapChain(IntPtr swapChain, uint syncInterval, uint flags)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, uint, int>)Slot(swapChain, 8);
        return fn(swapChain, syncInterval, flags);
    }

    private static int GetSwapChainBuffer(IntPtr swapChain, uint bufferIndex, in Guid riid, out IntPtr surface)
    {
        fixed (Guid* pRiid = &riid)
        fixed (IntPtr* pOut = &surface)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, Guid*, IntPtr*, int>)Slot(swapChain, 9);
            return fn(swapChain, bufferIndex, pRiid, pOut);
        }
    }

    private static int ResizeSwapChainBuffers(IntPtr swapChain, uint bufferCount, uint width, uint height, uint format, uint flags)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, uint, uint, uint, uint, int>)Slot(swapChain, 13);
        return fn(swapChain, bufferCount, width, height, format, flags);
    }

    private static int SetMatrixTransform(IntPtr swapChain2, DXGI_MATRIX_3X2_F* matrix)
    {
        // IUnknown(0..2) + IDXGIObject(3..6) + IDXGIDeviceSubObject(7) + IDXGISwapChain(8..17)
        // + IDXGISwapChain1(18..28) + IDXGISwapChain2: SetSourceSize(29)..GetWaitable(33), SetMatrixTransform(34)
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, DXGI_MATRIX_3X2_F*, int>)Slot(swapChain2, 34);
        return fn(swapChain2, matrix);
    }

    private static int CreateTexture2D(IntPtr device, D3D11_TEXTURE2D_DESC* desc, IntPtr initialData, out IntPtr texture)
    {
        fixed (IntPtr* pOut = &texture)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, D3D11_TEXTURE2D_DESC*, IntPtr, IntPtr*, int>)Slot(device, 5);
            return fn(device, desc, initialData, pOut);
        }
    }

    private static void CopyResource(IntPtr context, IntPtr dst, IntPtr src)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, IntPtr, IntPtr, void>)Slot(context, 47);
        fn(context, dst, src);
    }

    private static void UpdateSubresource(
        IntPtr context,
        IntPtr dstResource,
        uint dstSubresource,
        IntPtr dstBox,
        IntPtr srcData,
        uint srcRowPitch,
        uint srcDepthPitch)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, IntPtr, uint, IntPtr, IntPtr, uint, uint, void>)Slot(context, 48);
        fn(context, dstResource, dstSubresource, dstBox, srcData, srcRowPitch, srcDepthPitch);
    }
}
