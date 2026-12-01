import Foundation
import Observation

/// The user's saved routines, kept as JSON in Application Support.
@MainActor @Observable
public final class Library {
    public var routines: [Routine] {
        didSet { save() }
    }

    @ObservationIgnored private let file: URL

    public init(file: URL? = nil) {
        let file = file ?? URL.applicationSupportDirectory.appending(path: "Electricitree/routines.json")
        self.file = file
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([Routine].self, from: data) {
            routines = saved
        } else {
            routines = Routine.samples
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(routines).write(to: file, options: .atomic)
        } catch {
            print("could not save routines: \(error.localizedDescription)")
        }
    }
}
