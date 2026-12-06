import AppKit
import CoreImage.CIFilterBuiltins

enum CastPairingCode {
    static func image(_ url: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.utf8)
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}

enum CastMetrics {
    static let windowWidth: CGFloat = 460
    static let windowHeight: CGFloat = 700
    static let minimumWidth: CGFloat = 398
    static let minimumHeight: CGFloat = 540
    static let formWidth: CGFloat = 520
    static let margin: CGFloat = 20
    static let spacing: CGFloat = 12
    static let codeSize: CGFloat = 252
    static let codeMargin: CGFloat = 20
}
