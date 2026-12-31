import BubbleKit
import PhotosUI
import QuickLook
import SwiftUI

/// One drop of glass that swells into every control there is. Whatever is
/// going on, like a live microphone, drips off it.
struct SessionControls: View {
    let session: SessionController
    @Binding var keyboard: Bool
    @Binding var editingKeys: Bool
    let close: () -> Void

    @Environment(AppStore.self) private var store
    @Namespace private var glass
    @State private var open = false
    @State private var choosing = false
    @State private var settings = false
    @State private var photos = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var browsing = false
    @State private var shown: URL?

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if open {
                Color.black.opacity(0.001).onTapGesture { fold() }.accessibilityHidden(true)
            }
            GlassEffectContainer(spacing: 22) {
                VStack(alignment: .trailing, spacing: 12) {
                    if let c = session.camera { cameraDrop(c) }
                    ForEach(session.transfers) { transferDrop($0) }
                    if let n = session.note { noteDrop(n) }
                    HStack(alignment: .bottom, spacing: 12) {
                        if session.microphoneOn, !open { microphoneDrop }
                        blob
                    }
                }
            }
            .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .sheet(isPresented: $settings) { SettingsView(computer: session.hostKey).navigationTransition(.zoom(sourceID: "settings", in: glass)) }
        .photosPicker(isPresented: $photos, selection: $picked, maxSelectionCount: 50, preferredItemEncoding: .current)
        .fileImporter(isPresented: $browsing, allowedContentTypes: [.item], allowsMultipleSelection: true) { r in
            if case .success(let urls) = r { session.sendFiles(urls) }
        }
        .quickLookPreview($shown)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            Task { for i in items { await send(i) } }
        }
    }

    private func fold() { withAnimation(.spring(duration: 0.42, bounce: 0.24)) { open = false; choosing = false } }

    private var blob: some View {
        ZStack(alignment: .bottomTrailing) {
            if open {
                panel.transition(.scale(scale: 0.3, anchor: .bottomTrailing).combined(with: .opacity))
            } else {
                Button { withAnimation(.spring(duration: 0.5, bounce: 0.32)) { open = true } } label: {
                    Image(systemName: "ellipsis").font(.system(size: 20, weight: .semibold)).frame(width: 54, height: 54).contentShape(.circle)
                }
                .buttonStyle(.plain).accessibilityLabel("Controls").transition(.opacity)
            }
        }
        .glassEffect(.regular.interactive(!open), in: .rect(cornerRadius: open ? 34 : 27))
        .glassEffectID("blob", in: glass)
    }

    private var panel: some View {
        let can = session.abilities
        return Group {
            if choosing {
                HStack(spacing: 8) {
                    tile("Photos", "photo.on.rectangle") { photos = true; fold() }
                    tile("Files", "folder") { browsing = true; fold() }
                    tile("Back", "chevron.left") { withAnimation(.bouncy) { choosing = false } }
                }
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            } else {
                Grid(horizontalSpacing: 8, verticalSpacing: 14) {
                    GridRow {
                        tile("Keyboard", "keyboard") { keyboard.toggle(); fold() }
                        tile("Keys", "command.square") { fold(); withAnimation(.spring(duration: 0.55, bounce: 0.25)) { editingKeys = true } }
                        tile("Sound", session.soundOn ? "speaker.wave.2.fill" : "speaker.slash", on: session.soundOn) { session.setSound(!session.soundOn) }
                        tile("Settings", "slider.horizontal.3") { settings = true }.matchedTransitionSource(id: "settings", in: glass)
                    }
                    GridRow {
                        if can.contains(.files) { tile("Send", "arrow.up.doc") { withAnimation(.bouncy) { choosing = true } } }
                        if can.contains(.microphone) { tile("Microphone", session.microphoneOn ? "mic.fill" : "mic", on: session.microphoneOn) { session.toggleMicrophone() } }
                        if can.contains(.camera) { tile("Camera", session.camera != nil ? "video.fill" : "video", on: session.camera != nil) { session.toggleCamera() } }
                        tile("Close", "xmark") { fold(); close() }
                    }
                }
                .transition(.scale(scale: 1.1).combined(with: .opacity))
            }
        }
        .padding(18)
    }

    private func tile(_ name: String, _ symbol: String, on: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 20, weight: .medium)).contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(on ? AnyShapeStyle(.black) : AnyShapeStyle(.primary))
                    .frame(width: 54, height: 54)
                    .background(on ? AnyShapeStyle(Theme.yellow) : AnyShapeStyle(.primary.opacity(0.1)), in: .circle)
                Text(name).font(Theme.sans(12, relativeTo: .caption)).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(.primary)
            }
            .frame(width: 70).contentShape(.rect)
        }
        .buttonStyle(PressableStyle()).accessibilityLabel(name).accessibilityAddTraits(on ? .isSelected : [])
    }

    private var microphoneDrop: some View {
        Button { session.toggleMicrophone() } label: {
            Image(systemName: "mic.fill").font(.system(size: 18, weight: .semibold)).foregroundStyle(.black).frame(width: 54, height: 54).contentShape(.circle)
        }
        .buttonStyle(.plain).accessibilityLabel("Turn off the microphone")
        .glassEffect(.regular.tint(Theme.yellow).interactive(), in: .circle)
        .glassEffectID("microphone", in: glass).glassEffectTransition(.matchedGeometry)
    }

    private func cameraDrop(_ c: PhoneCamera) -> some View {
        CameraPreview(session: c.session).clipShape(.circle).frame(width: 92, height: 92).padding(5)
            .overlay(alignment: .bottomLeading) {
                Button("Turn the camera around", systemImage: "arrow.triangle.2.circlepath") { c.flip() }
                    .labelStyle(.iconOnly).font(.system(size: 13, weight: .bold)).foregroundStyle(.black)
                    .frame(width: 32, height: 32).background(Theme.yellow, in: .circle).contentShape(.circle.inset(by: -6)).buttonStyle(PressableStyle())
            }
            .glassEffect(.regular, in: .circle)
            .glassEffectID("camera", in: glass).glassEffectTransition(.matchedGeometry)
    }

    private func transferDrop(_ p: FileTransfers.Progress) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().stroke(.primary.opacity(0.15), lineWidth: 4)
                Circle().trim(from: 0, to: max(0.02, p.fraction)).stroke(p.state == .failed ? Theme.pink : Theme.yellow, style: .init(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90)).animation(.smooth, value: p.fraction)
                Image(systemName: p.state == .done ? "checkmark" : p.state == .failed ? "exclamationmark" : p.incoming ? "arrow.down" : "arrow.up")
                    .font(.system(size: 12, weight: .bold)).contentTransition(.symbolEffect(.replace))
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(p.name).font(Theme.sans(15).weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(p.state == .failed ? "Didn't make it" : p.state == .moving ? "\(Int(p.fraction * 100))%" : p.incoming ? "Tap to open" : "On \(session.name)")
                    .font(Theme.sans(13)).foregroundStyle(.secondary).contentTransition(.numericText())
            }
            Button("Dismiss", systemImage: "xmark") { session.dismiss(p) }.labelStyle(.iconOnly).font(.system(size: 13, weight: .bold)).frame(width: 36, height: 36).buttonStyle(.plain)
        }
        .padding(.leading, 13).padding(.trailing, 6).frame(height: 56).frame(maxWidth: 300, alignment: .leading).fixedSize(horizontal: true, vertical: false)
        .contentShape(.capsule).onTapGesture { if let f = p.file { shown = f } }
        .glassEffect(.regular.interactive(), in: .capsule)
        .glassEffectID("file\(p.id)", in: glass).glassEffectTransition(.matchedGeometry)
        .accessibilityElement(children: .combine)
    }

    private func noteDrop(_ words: String) -> some View {
        Text(words).font(Theme.sans(15).weight(.medium)).padding(.horizontal, 18).frame(minHeight: 46)
            .glassEffect(.regular, in: .capsule)
            .glassEffectID("note", in: glass).glassEffectTransition(.matchedGeometry)
    }

    private func send(_ i: PhotosPickerItem) async {
        guard let f = try? await i.loadTransferable(type: PickedFile.self) else { return session.say("Couldn't read that photo") }
        session.sendCopy(f.url, name: f.name)
    }
}

/// A photo or video as the file it is, copied somewhere of our own.
private struct PickedFile: Transferable {
    let url: URL, name: String
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { r in
            let copy = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.copyItem(at: r.file, to: copy)
            return PickedFile(url: copy, name: r.file.lastPathComponent)
        }
    }
}
