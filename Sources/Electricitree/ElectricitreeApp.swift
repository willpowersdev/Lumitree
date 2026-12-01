import ElectricitreeKit
import SwiftUI

@main
struct ElectricitreeApp: App {
    @State private var player = RoutinePlayer(hub: StrandHub())
    @State private var library = Library()

    #if os(macOS)
    init() {
        // Lets the window come forward when the app is run unbundled with `swift run`.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    #endif

    var body: some Scene {
        WindowGroup("Lumitree") {
            ContentView(player: player, library: library)
                #if os(macOS)
                .frame(minWidth: 820, minHeight: 520)
                #endif
        }
    }
}

struct ContentView: View {
    let player: RoutinePlayer
    @Bindable var library: Library
    /// What the detail column shows. Nil on iPhone means the list itself is on screen.
    enum Selection: Hashable {
        case live, routine(Routine.ID)
    }

    #if os(macOS)
    @State private var selection: Selection? = .live
    #else
    @State private var selection: Selection?
    #endif

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label("Live control", systemImage: "slider.horizontal.3")
                    .tag(Selection.live)
                Section("Routines") {
                    ForEach(library.routines) { routine in
                        Label(routine.name, systemImage: player.playing == routine.id ? "play.fill" : "sparkles")
                            .tag(Selection.routine(routine.id))
                            .contextMenu {
                                Button("Delete", role: .destructive) { delete(routine.id) }
                            }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Button("New Routine", systemImage: "plus") {
                        let routine = Routine(name: "New routine", steps: [Step(content: .looks([.solid(HSV(hue: 0))]))])
                        library.routines.append(routine)
                        selection = .routine(routine.id)
                    }
                    .buttonStyle(.borderless)
                    StrandStatus(hub: player.hub)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .navigationTitle("Lumitree")
            .navigationSplitViewColumnWidth(min: 200, ideal: 220)
        } detail: {
            if case .routine(let id) = selection, let index = library.routines.firstIndex(where: { $0.id == id }) {
                RoutineEditor(routine: $library.routines[index], player: player)
                    .id(library.routines[index].id)
            } else {
                LiveView(player: player)
            }
        }
    }

    private func delete(_ id: Routine.ID) {
        if player.playing == id { player.stop() }
        if selection == .routine(id) { selection = .live }
        library.routines.removeAll { $0.id == id }
    }
}

/// A line per strand showing whether it is connected.
struct StrandStatus: View {
    let hub: StrandHub

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if hub.bluetoothState == .unauthorized {
                Text("Bluetooth access is off for this app. Allow it in System Settings › Privacy & Security › Bluetooth.")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if hub.strands.isEmpty {
                Text("Looking for strands…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(hub.strands) { strand in
                HStack(spacing: 6) {
                    Circle()
                        .fill(strand.isConnected ? .green : .gray)
                        .frame(width: 7, height: 7)
                    Text(strand.name)
                    Spacer()
                    Text(strand.isConnected ? "\(strand.rssi) dBm" : "connecting")
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .monospacedDigit()
            }
        }
    }
}
