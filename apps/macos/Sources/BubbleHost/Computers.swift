import BubbleKit
import SwiftUI

typealias Theme = Look

/// Another computer that this Mac has been paired with.
struct Computer: Codable, Identifiable, Equatable {
    var key: Data
    var name: String
    var system: ComputerSystem
    var addresses: [String]
    var port: UInt16
    /// Nil uses the app's.
    var settings: ConnectionSettings?
    var id: Data { key }
}

/// Client mode: the computers this Mac can connect to.
@MainActor @Observable
final class Computers {
    enum Adding: Equatable { case no, busy, failed(String) }
    var all: [Computer] { didSet { if !demo { Store.computers = all }; for w in windows.values { w.settingsChanged() } } }
    var settings: ConnectionSettings { didSet { if !demo { Store.connection = settings }; for w in windows.values { w.settingsChanged() } } }
    private(set) var up: [Data: Bool] = [:]
    private(set) var adding = Adding.no
    @ObservationIgnored private var windows: [Data: RemoteWindow] = [:]
    let demo: Bool

    init(demo: Bool = false) { self.demo = demo; all = demo ? [] : Store.computers; settings = demo ? .init() : Store.connection }

    func settings(for key: Data) -> ConnectionSettings { all.first { $0.key == key }?.settings ?? settings }
    func set(_ s: ConnectionSettings, for key: Data) {
        if let n = all.firstIndex(where: { $0.key == key }), all[n].settings != nil { all[n].settings = s } else { settings = s }
    }

    /// Takes the letters under the code, or its link.
    func add(_ text: String) {
        guard adding != .busy else { return }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = URL(string: text).flatMap(PairingInvite.init(url:)), typed = TypedCode(text)
        guard link != nil || typed != nil else { adding = .failed("That isn't a whole code. It has 20 letters and digits."); return }
        adding = .busy
        Task {
            do {
                let i = if let link { link } else { try await ClientSession.find(typed!) }
                guard i.hostKey != Store.identity.publicKey.rawRepresentation else { adding = .failed("That's this Mac's own code."); return }
                try await ClientSession.pair(with: i, identity: Store.identity, name: Store.name)
                let c = Computer(key: i.hostKey, name: i.name, system: i.system == "mac" ? .mac : .linux, addresses: i.addresses, port: i.port)
                withAnimation(.bouncy) {
                    if let n = all.firstIndex(where: { $0.key == c.key }) { all[n].addresses = c.addresses; all[n].port = c.port } else { all.append(c) }
                    up[c.key] = true
                    adding = .no
                }
            } catch {
                withAnimation(.bouncy) { adding = .failed("That didn't work. Codes last five minutes and work once, so show a new one, and check that both computers are on the same network or Tailscale.") }
            }
        }
    }

    func refresh() async {
        await withTaskGroup(of: (Data, Bool).self) { group in
            for c in all { group.addTask { (c.key, await ClientSession.answers(c.addresses, port: c.port)) } }
            for await (k, u) in group where up[k] != u { withAnimation(.smooth) { up[k] = u } }
        }
    }

    @discardableResult func open(_ c: Computer) -> RemoteWindow {
        if let w = windows[c.key] { w.show(); return w }
        let w = RemoteWindow(c, self) { [weak self] in self?.windows[c.key] = nil }
        windows[c.key] = w
        w.show()
        return w
    }

    func remove(_ c: Computer) {
        windows[c.key]?.window.close()
        withAnimation(.bouncy) { all.removeAll { $0.key == c.key } }
    }
}

/// The page of client mode.
struct ComputersView: View {
    @Environment(Computers.self) private var computers
    @State private var code = ""
    @State private var showField = false
    @State private var renaming: Computer?
    @State private var adjusting: Computer?
    @State private var newName = ""
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            ForEach(computers.all) { c in
                Button { computers.open(c) } label: { ComputerTile(computer: c, up: computers.up[c.key]) }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Rename") { newName = c.name; renaming = c }
                        Button("Settings") { adjusting = c }
                        Button("Remove", role: .destructive) { computers.remove(c) }
                    }
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
            if computers.all.isEmpty {
                Text("Open Bubble on another computer and show its code. You only do this once for each one.").foregroundStyle(Look.mute)
            }
            if showField || computers.all.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("", text: $code, prompt: Text("XXXXX-XXXXX-XXXXX-XXXXX"))
                        .textFieldStyle(.plain).font(.system(size: 17, weight: .medium, design: .monospaced)).focused($typing)
                        .padding(.horizontal, 14).frame(height: 44)
                        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(typing ? Look.yellow : Look.line, lineWidth: 2) }
                        .disabled(computers.adding == .busy)
                        .onSubmit { computers.add(code) }
                        .onChange(of: code) { _, t in
                            guard !t.hasPrefix("bubble:") else { return }
                            let neat = TypedCode.neat(t)
                            if neat != t { code = neat } else if TypedCode(neat) != nil { computers.add(neat) }
                        }
                        .accessibilityLabel("Code")
                    switch computers.adding {
                    case .no: Text("The letters under the other computer's code.").font(Look.sans(13)).foregroundStyle(Look.mute)
                    case .busy: Text("Saying hello").font(Look.sans(13)).foregroundStyle(Look.mute)
                    case .failed(let why): Text(why).padding(12).background(Look.yellow.opacity(0.3), in: .rect(cornerRadius: 12))
                    }
                }
                .onChange(of: computers.all.count) { code = ""; showField = false }
            } else {
                Button("Add a computer") { showField = true; typing = true }.buttonStyle(Solid())
            }
        }
        .task { while !Task.isCancelled { await computers.refresh(); try? await Task.sleep(for: .seconds(5)) } }
        .sheet(item: $adjusting) { ComputerSettings(key: $0.key, computers: computers) }
        .alert("Rename", isPresented: Binding { renaming != nil } set: { if !$0 { renaming = nil } }) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !n.isEmpty, let i = computers.all.firstIndex(where: { $0.id == renaming?.id }) { computers.all[i].name = n }
            }
        }
    }
}

private struct ComputerTile: View {
    let computer: Computer
    let up: Bool?
    @State private var over = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ComputerFace(system: computer.system, mood: up.map { $0 ? .awake : .asleep } ?? .looking).frame(height: 74).padding(.leading, 6)
                .offset(y: over ? -4 : 0)
            Capsule().fill(Look.ink).frame(height: 5)
                .overlay(alignment: .leading) { GeometryReader { g in Capsule().fill(Look.yellow).frame(width: up == true ? g.size.width : 0) } }
                .clipShape(.capsule).animation(.spring(duration: 0.8, bounce: 0.15), value: up).padding(.top, 3)
            HStack(alignment: .firstTextBaseline) {
                Text(computer.name).font(Look.serif(22))
                Spacer()
                Text(up == nil ? "Looking for it" : up == true ? "Ready" : "Not answering").font(Look.sans(13)).foregroundStyle(Look.mute)
            }
            .padding(.top, 9)
        }
        .contentShape(.rect)
        .onHover { over = $0 }.animation(.spring(duration: 0.3, bounce: 0.5), value: over)
        .accessibilityElement(children: .combine)
    }
}
