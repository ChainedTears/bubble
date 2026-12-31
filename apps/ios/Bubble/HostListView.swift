import BubbleKit
import SwiftUI

struct HostListView: View {
    @Environment(AppStore.self) private var store
    @State private var editing: Host?
    @State private var showSettings = ProcessInfo.processInfo.arguments.contains("-settings")
    @State private var practicing = ProcessInfo.processInfo.arguments.contains("-practice")
    @State private var notReady: Host?
    @State private var pairing = false
    @State private var session: SessionController?
    /// A pairing link that was opened, for the sheet to use.
    @State private var link: URL?
    @State private var renaming: Host?
    @State private var newName = ""
    /// Where each computer is, so that it can leave from there and come back.
    @State private var tiles: [Host.ID: Tile] = [:]
    @State private var opened: Host.ID?
    @Namespace private var zoom

    var body: some View {
        ZStack {
            list.accessibilityHidden(session != nil)
            if let c = session {
                SessionView(session: c, home: { opened.flatMap { tiles[$0] } }) { session = nil; opened = nil }.id(c.id).transition(.identity)
            }
        }
        // A session takes the whole screen, and the gestures at its edges.
        .statusBarHidden(session != nil)
        .persistentSystemOverlays(session == nil ? .automatic : .hidden)
        .defersSystemGestures(on: session == nil ? [] : .all)
    }

    private var list: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top) {
                        Headline()
                        Spacer(minLength: 0)
                        BubbleDoodle()
                    }
                    .padding(.bottom, 26)

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 24)], spacing: 30) {
                        ForEach(store.hosts) { host in
                            Button { open(host) } label: {
                                HostTile(host: host, state: store.reachability[host.id] ?? .checking, out: opened == host.id, stuck: notReady?.id == host.id) { tiles[host.id, default: Tile()][keyPath: $0] = $1 }
                            }
                            .matchedTransitionSource(id: host.id.uuidString, in: zoom)
                            .buttonStyle(PressableStyle())
                            .transition(.scale(scale: 0.4).combined(with: .opacity))
                            .contextMenu {
                                Button("Rename", systemImage: "pencil") { newName = host.name; renaming = host }
                                Button("Settings", systemImage: "slider.horizontal.3") { editing = host }
                                Button("Remove", systemImage: "trash", role: .destructive) {
                                    store.hosts.removeAll { $0.id == host.id }
                                }
                            }
                        }
                    }

                    if store.hosts.isEmpty {
                        VStack(alignment: .leading, spacing: 18) {
                            ComputerFace(system: .linux, mood: .asleep).frame(height: 92).padding(.leading, 6)
                            Text("Open Bubble on a computer and show its code. You only do this once for each one.").foregroundStyle(Theme.mute)
                            Button("Add a computer") { link = nil; pairingFrom = "first"; pairing = true }
                                .buttonStyle(SolidButton()).matchedTransitionSource(id: "first", in: zoom)
                        }
                    }

                    Button("Practice the trackpad") { practicing = true }
                        .buttonStyle(SolidButton())
                        .matchedTransitionSource(id: "practice", in: zoom)
                        .padding(.top, 36)
                }
                .padding(.horizontal, 22).padding(.vertical, 18)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.paper)
            .refreshable { await store.refresh() }
            .toolbar {
                ToolbarItem { Button("Settings", systemImage: "slider.horizontal.3") { showSettings = true } }
                    .matchedTransitionSource(id: "settings", in: zoom)
                ToolbarItem {
                    Button("Add computer", systemImage: "plus") {
                        link = nil; pairingFrom = "add"; pairing = true
                    }
                }
                .matchedTransitionSource(id: "add", in: zoom)
            }
        }
        .task { await store.refresh() }
        .sheet(isPresented: $showSettings) { SettingsView().navigationTransition(.zoom(sourceID: "settings", in: zoom)) }
        .sheet(item: $editing) { h in
            HostEditor(host: h).navigationTransition(.zoom(sourceID: h.id.uuidString, in: zoom))
        }
        .fullScreenCover(isPresented: $practicing) { PracticeView().navigationTransition(.zoom(sourceID: "practice", in: zoom)) }
        .sheet(isPresented: $pairing) { PairingView(link: link).navigationTransition(.zoom(sourceID: pairingFrom, in: zoom)) }
        .onOpenURL { link = $0; pairingFrom = "add"; pairing = true }
        .alert("Rename", isPresented: Binding { renaming != nil } set: { if !$0 { renaming = nil } }) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !n.isEmpty, let i = store.hosts.firstIndex(where: { $0.id == renaming?.id }) { store.hosts[i].name = n }
            }
        }
        .task {
            #if DEBUG
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-pair"), let u = args.dropFirst(i + 1).first.flatMap(URL.init(string:)), let v = PairingInvite(url: u),
               let h = try? await store.add(v) { open(h) }
            #endif
        }
    }

    @State private var pairingFrom = "add"

    private func open(_ host: Host) {
        guard host.key != nil else { link = nil; pairingFrom = host.id.uuidString; pairing = true; return }
        if store.reachability[host.id] == .offline {
            withAnimation(.bouncy) { notReady = notReady?.id == host.id ? nil : host }
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            Task { await store.refresh(); if store.reachability[host.id] == .ready { withAnimation(.bouncy) { notReady = nil } } }
            return
        }
        notReady = nil
        session?.close()
        opened = host.id
        session = SessionController(host: host, builtIn: host.key.flatMap { store.builtIn[$0] }, settings: host.settings ?? store.settings)
    }
}

private struct Headline: View {
    var body: some View {
        VStack(alignment: .leading, spacing: -10) {
            Text("Pick a")
            Text("computer").marked()
        }
        .font(Theme.serif(44, relativeTo: .largeTitle))
        .tracking(-0.8)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Hidden at once, even while a press is still springing back, since the same
/// thing is already on its way across the screen.
private struct Gone: ViewModifier {
    let on: Bool
    init(_ on: Bool) { self.on = on }
    func body(content: Content) -> some View { content.opacity(on ? 0 : 1).transaction(value: on) { $0.animation = nil } }
}

/// The computer sits on a thick rule, with its name underneath.
private struct HostTile: View {
    let host: Host
    let state: AppStore.Reachability
    /// It has gone to the middle of the screen, line and all.
    let out: Bool
    /// It was tapped but isn't answering.
    let stuck: Bool
    let placed: (WritableKeyPath<Tile, CGRect>, CGRect) -> Void
    @State private var shake = 0

    private var mood: ComputerFace.Mood {
        switch state { case .checking: .looking; case .ready: .awake; case .offline: .asleep }
    }
    private var status: String {
        switch state {
        case .checking: "Looking for it"
        case .ready: host.key == nil ? "Tap to pair" : "Ready"
        case .offline: host.key == nil ? "Not set up" : "Not answering"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ComputerFace(system: host.system, mood: mood)
                .frame(height: 92)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { placed(\.face, $0) }
                .modifier(Gone(out))
                .padding(.leading, 6)
                .keyframeAnimator(initialValue: 0.0, trigger: shake) { v, x in v.offset(x: x) } keyframes: { _ in
                    KeyframeTrack { for x in [-9.0, 8, -6, 4, 0] { SpringKeyframe(x, duration: 0.09) } }
                }
            // Yellow pours along the shelf once the computer answers.
            Capsule().fill(Theme.ink).frame(height: 5)
                .overlay(alignment: .leading) {
                    GeometryReader { g in Capsule().fill(Theme.yellow).frame(width: state == .ready ? g.size.width : 0) }
                }
                .clipShape(.capsule)
                .animation(.spring(duration: 0.8, bounce: 0.15), value: state)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { placed(\.line, $0) }
                .modifier(Gone(out))
                .padding(.top, 3)
            HStack(alignment: .firstTextBaseline) {
                Text(host.name).font(Theme.serif(25))
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { placed(\.name, $0) }
                    .modifier(Gone(out))
                Spacer()
                Text(status).font(Theme.sans(15, relativeTo: .subheadline)).foregroundStyle(Theme.mute)
            }
            .padding(.top, 12)
            Text(host.addresses.first ?? "").font(Theme.sans(15, relativeTo: .subheadline)).foregroundStyle(Theme.mute)
                .padding(.top, 2)
            if stuck {
                Text("Check that it's awake, that Bubble is running on it, and that you're on the same network or Tailscale.")
                    .font(Theme.sans(15, relativeTo: .subheadline)).multilineTextAlignment(.leading)
                    .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.yellow.opacity(0.3), in: .rect(cornerRadius: 16)).padding(.top, 12)
                    .transition(.scale(scale: 0.3, anchor: .top).combined(with: .opacity))
            }
        }
        .onChange(of: stuck) { _, on in if on { shake += 1 } }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

/// One computer: its name, where it is, and how it looks if not like the others.
private struct HostEditor: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State var host: Host
    @State private var addresses = ""
    @FocusState private var naming: Bool

    private var parsed: [String] {
        addresses.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $host.name).focused($naming).font(Theme.serif(26)).submitLabel(.done)
                } header: { FormHeader("Name") }
                Section {
                    TextField("mac.local, 100.64.0.1", text: $addresses, axis: .vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                } header: { FormHeader("Addresses") } footer: {
                    Text("Local and Tailscale, from its code. Bubble uses whichever answers first.")
                }
                Section {
                    Toggle("Its own settings", isOn: Binding { host.settings != nil } set: { on in withAnimation(.smooth) { host.settings = on ? store.settings : nil } })
                        .tint(Theme.yellow)
                } footer: { Text("Otherwise it follows the settings on the first page.") }
                if host.settings != nil {
                    StreamSections(settings: Binding { host.settings ?? store.settings } set: { host.settings = $0 })
                }
            }
            .paperForm()
            .navigationTitle(host.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", role: .confirm) {
                        host.addresses = parsed
                        host.name = host.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let i = store.hosts.firstIndex(where: { $0.id == host.id }) { store.hosts[i] = host }
                        dismiss()
                        Task { await store.refresh() }
                    }
                    .disabled(host.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || parsed.isEmpty)
                }
            }
        }
        .onAppear { addresses = host.addresses.joined(separator: ", ") }
    }
}
