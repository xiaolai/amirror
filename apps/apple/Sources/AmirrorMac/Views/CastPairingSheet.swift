import CoreImage.CIFilterBuiltins
import SwiftUI

struct CastPairingSheet: View {
    @Bindable var state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: AppleDesignTokens.space12) {
            HStack {
                Text("Helper Wi-Fi Cast")
                    .font(.title3)
                Spacer()
                Label(state.castVideoMode == "Idle" ? "Secure Local Pairing" : state.castVideoMode, systemImage: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: AppleDesignTokens.space16) {
                qrPreview
                    .frame(width: AppleDesignTokens.qrCodeSize, height: AppleDesignTokens.qrCodeSize)
                    .padding(AppleDesignTokens.qrCodePadding)
                    .background(AppleDesignTokens.controlBackground)
                    .clipShape(RoundedRectangle(cornerRadius: AppleDesignTokens.radiusMedium))

                VStack(alignment: .leading, spacing: AppleDesignTokens.space8) {
                    Text("Scan from aMirror Helper")
                        .font(.headline)
                    Text("Connects directly over your local Wi-Fi with a session-pinned certificate. Remote controls stay off until you allow them on your Android device.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !state.castAdvertiseIP.isEmpty {
                        LabeledContent("LAN Address", value: state.castListenerPort > 0 ? "\(state.castAdvertiseIP):\(state.castListenerPort)" : state.castAdvertiseIP)
                            .font(.caption)
                            .monospacedDigit()
                    }
                    if !state.castFingerprintHex.isEmpty {
                        Text("SHA-256: \(state.castFingerprintHex.prefix(24))…")
                            .font(.caption)
                            .fontDesign(.monospaced)
                            .foregroundStyle(.secondary)
                    }
                    Text(state.castPairingStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: AppleDesignTokens.space8) {
                        Button("New Pairing Code") {
                            state.startCastListener()
                        }
                        .adaptiveGlassButton(prominent: true)
                        if state.castListenerSessionId != nil {
                            Button("Stop Listener") {
                                state.stopCastListener()
                            }
                            .adaptiveGlassButton()
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: AppleDesignTokens.space8) {
                Text("Trusted Helpers")
                    .font(.headline)
                List {
                    if state.trustedCastDevices.isEmpty {
                        Text("No paired Helper devices yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(state.trustedCastDevices) { entry in
                            HStack {
                                VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                                    Text(entry.name)
                                    Text(entry.boundAdbDeviceId.map { "Bound to \($0)" } ?? "Unbound")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Forget", role: .destructive) {
                                    state.forgetHelperDevice(deviceId: entry.deviceId)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(AppleDesignTokens.space16)
        .frame(
            minWidth: AppleDesignTokens.sheetMinWidth,
            idealWidth: AppleDesignTokens.sheetIdealWidth,
            minHeight: AppleDesignTokens.sheetMinHeight,
            idealHeight: AppleDesignTokens.sheetIdealHeight
        )
        .onAppear {
            if state.castListenerSessionId == nil {
                state.startCastListener()
            }
        }
    }

    @ViewBuilder
    private var qrPreview: some View {
        if let cgImage = Self.makeQRCode(state.castPairingURL) {
            Image(decorative: cgImage, scale: 1)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "qrcode")
                .font(.system(size: AppleDesignTokens.heroIconSize))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private static func makeQRCode(_ text: String) -> CGImage? {
        guard !text.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
