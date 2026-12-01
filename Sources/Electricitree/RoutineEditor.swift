import ElectricitreeKit
import SwiftUI

struct RoutineEditor: View {
    @Binding var routine: Routine
    let player: RoutinePlayer

    private var isPlaying: Bool { player.playing == routine.id }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $routine.name)
                Toggle("Repeat until stopped", isOn: $routine.repeats)
            }
            ForEach($routine.steps) { $step in
                Section {
                    StepEditor(step: $step, strandCount: max(player.hub.strands.count, 1))
                } header: {
                    HStack {
                        Text("Step \((routine.steps.firstIndex { $0.id == step.id } ?? 0) + 1)")
                        Spacer()
                        Button("Delete Step", systemImage: "trash") {
                            routine.steps.removeAll { $0.id == step.id }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(routine.steps.count == 1)
                    }
                }
            }
            Section {
                Button("Add Step", systemImage: "plus") {
                    routine.steps.append(Step(content: routine.steps.last?.content ?? .looks([.solid(HSV(hue: 0))])))
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(routine.name)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(isPlaying ? "Stop" : "Play", systemImage: isPlaying ? "stop.fill" : "play.fill") {
                    if isPlaying { player.stop() } else { player.play(routine) }
                }
                .disabled(player.hub.connected.isEmpty)
            }
        }
        // Edits made while playing take effect straight away.
        .onChange(of: routine) { _, edited in
            if isPlaying { player.play(edited) }
        }
    }
}

struct StepEditor: View {
    @Binding var step: Step
    let strandCount: Int

    private func periodLabel(_ kind: Program.Kind) -> String {
        switch kind {
        case .chase, .shuffle: "Seconds per beat"
        case .rainbow, .breathe: "Seconds per cycle"
        case .transporter: "Seconds of transition"
        }
    }

    private var isProgram: Bool {
        if case .program = step.content { true } else { false }
    }

    var body: some View {
        LabeledContent("Lasts") {
            Stepper("\(step.seconds.formatted()) s", value: $step.seconds, in: 0.5...3600, step: step.seconds < 10 ? 0.5 : 5)
        }
        Picker("Shows", selection: Binding(get: { isProgram }, set: { program in
            step.content = program ? .program(Program(kind: .chase)) : .looks([.solid(HSV(hue: 0))])
        })) {
            Text("Fixed looks").tag(false)
            Text("Moving pattern").tag(true)
        }

        switch step.content {
        case .looks(let looks):
            LabeledContent("Fade in") {
                Stepper("\(step.fade.formatted()) s", value: $step.fade, in: 0...60, step: 0.5)
            }
            Toggle("Different look on each strand", isOn: Binding(get: { looks.count > 1 }, set: { separate in
                step.content = .looks(separate ? Array(repeating: looks.first ?? .off, count: strandCount) : Array(looks.prefix(1)))
            }))
            ForEach(looks.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 8) {
                    if looks.count > 1 {
                        Text("Strand \(index + 1)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    LookEditor(look: Binding(get: { looks[index] }, set: { new in
                        var edited = looks
                        edited[index] = new
                        step.content = .looks(edited)
                    }))
                }
            }
        case .program(let program):
            let binding = Binding(get: { program }, set: { step.content = .program($0) })
            Picker("Pattern", selection: binding.kind) {
                ForEach(Program.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            LabeledContent(periodLabel(program.kind)) {
                Stepper("\(program.period.formatted()) s", value: binding.period, in: 0.25...600, step: program.period < 5 ? 0.25 : 5)
            }
            if program.kind == .transporter {
                ColorPicker("Colour", selection: Binding(get: { (program.colors.first ?? .white).color },
                                                         set: { binding.colors.wrappedValue = [HSV($0)] }),
                            supportsOpacity: false)
                LabeledContent("Holds for", value: "\(max(step.seconds - program.period, 0).formatted()) s")
            } else if program.kind != .rainbow {
                LabeledContent("Colours") {
                    ColorRow(colors: binding.colors, minimum: 1)
                }
            }
        }
    }
}
