import AVFoundation
import BubbleKit
import SwiftUI
import VisionKit

/// Scans the code that a computer shows, or takes it typed or pasted, and adds
/// the computer. That happens once; afterwards a tap connects.
struct PairingView: View {
    /// A link that was opened from elsewhere.
    var link: URL? = nil
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    private enum Step: Equatable { case looking, adding(String, ComputerSystem), failed(String) }
    @State private var step = Step.looking
    @State private var camera = false
    @State private var typed = ""
    @State private var done = false
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: -6) { Text("Scan its"); Text("code").marked() }
                    .font(Theme.serif(38, relativeTo: .largeTitle)).tracking(-0.6)
                Spacer()
                Button("Close", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly).buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
            }
            Text("Open Bubble on your computer and show the code. You only do this once.").foregroundStyle(Theme.mute)
            ZStack {
                if case .adding(let name, let system) = step {
                    VStack(spacing: 14) {
                        ComputerFace(system: system, mood: done ? .awake : .looking).frame(height: 110)
                        Text(name).font(Theme.serif(28))
                        Text(done ? "Added" : "Saying hello").foregroundStyle(Theme.mute).contentTransition(.opacity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.card)
                } else if camera, !typing { Scanner(found: use) } else {
                    Text(camera ? "Type the letters under the code." : "Allow the camera in Settings to scan, or type the code below.")
                        .foregroundStyle(Theme.mute).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.card)
                }
            }
            .clipShape(.rect(cornerRadius: 24))
            if case .failed(let why) = step {
                Text(why).padding(14).frame(maxWidth: .infinity, alignment: .leading).background(Theme.yellow.opacity(0.3), in: .rect(cornerRadius: 16))
                    .transition(.scale(scale: 0.5, anchor: .top).combined(with: .opacity))
            }
            HStack(spacing: 12) {
                TextField("Or type the code", text: $typed)
                    .font(.system(size: 16, weight: .medium, design: .monospaced)).focused($typing)
                    .textInputAutocapitalization(.characters).autocorrectionDisabled().keyboardType(.asciiCapable).submitLabel(.done)
                    .padding(.horizontal, 14).frame(height: 46).background(Theme.card, in: .rect(cornerRadius: 12))
                    .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1.5) }
                    .onChange(of: typed) { _, t in
                        let neat = TypedCode.neat(t)
                        if neat != t { typed = neat }
                        if let c = TypedCode(neat) { use(c) }
                    }
                PasteButton(payloadType: String.self) { items in
                    guard let t = items.first?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
                    Task { @MainActor in if let c = TypedCode(t) { use(c) } else { use(URL(string: t)) } }
                }
                .tint(Theme.ink)
            }
            .disabled(busy)
        }
        .padding(22)
        .font(Theme.sans(17)).foregroundStyle(Theme.ink).background(Theme.paper)
        .animation(.bouncy, value: step).animation(.bouncy, value: done)
        .task {
            if let link { return use(link) }
            camera = await AVCaptureDevice.requestAccess(for: .video) && DataScannerViewController.isSupported
        }
    }

    private var busy: Bool { if case .adding = step { true } else { false } }

    private func use(_ url: URL?) {
        guard let i = url.flatMap(PairingInvite.init(url:)) else { step = .failed("That code isn't from Bubble."); return }
        add(i.name, i.system) { i }
    }
    private func use(_ c: TypedCode) {
        typing = false
        add("Looking for it", nil) { try await ClientSession.find(c) }
    }

    private func add(_ name: String, _ system: String?, _ invite: @escaping () async throws -> PairingInvite) {
        guard !busy else { return }
        step = .adding(name, system == "mac" ? .mac : .linux)
        Task {
            do {
                let i = try await invite()
                step = .adding(i.name, i.system == "mac" ? .mac : .linux)
                try await store.add(i)
                done = true
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                try? await Task.sleep(for: .milliseconds(900))
                dismiss()
            } catch {
                typed = ""
                step = .failed("That didn't work. Codes last five minutes and work once, so show a new one, and check that this iPhone is on the same network or Tailscale.")
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    let found: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(found) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let c = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        c.delegate = context.coordinator
        try? c.startScanning()
        return c
    }
    func updateUIViewController(_ c: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ c: DataScannerViewController, coordinator: Coordinator) { c.stopScanning() }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private var found: ((URL) -> Void)?
        init(_ f: @escaping (URL) -> Void) { found = f }
        func dataScanner(_ s: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let b) in items {
                guard let u = b.payloadStringValue.flatMap(URL.init(string:)), u.scheme == "bubble", let f = found else { continue }
                found = nil // once
                f(u)
            }
        }
    }
}
