import ElectricitreeKit
import SwiftUI

/// Direct control: one card per strand, plus one that drives them all together.
struct LiveView: View {
    let player: RoutinePlayer
    @State private var looks: [Strand.ID: Look] = [:]
    @State private var shared = Look.solid(HSV(hue: 0))

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 16)], spacing: 16) {
                GroupBox("All strands") {
                    LookEditor(look: $shared)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: shared) { _, look in
                    for strand in player.hub.connected {
                        looks[strand.id] = look
                        player.show(look, on: strand)
                    }
                }
                ForEach(player.hub.strands) { strand in
                    GroupBox(strand.name) {
                        LookEditor(look: Binding(get: { looks[strand.id] ?? current(strand) }, set: { look in
                            looks[strand.id] = look
                            player.show(look, on: strand)
                        }))
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .disabled(!strand.isConnected)
                    }
                }
            }
            .padding()
        }
        .navigationTitle("Live control")
    }

    /// The look to show for a strand not yet edited here, from what its controller reports.
    private func current(_ strand: Strand) -> Look {
        guard let state = strand.state, state.isOn else { return .off }
        return switch state.mode {
        case .scene(let effect):
            .scene(index: LightScene.all.firstIndex { $0.effect == effect } ?? 0, colors: [], speed: max(state.speed, 1))
        default: .solid(state.color)
        }
    }
}
