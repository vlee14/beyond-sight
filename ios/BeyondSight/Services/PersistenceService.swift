import Foundation
import BeyondSightPhysics

/// Persists the apartment floorplan, localized/pinned emitter arrangement, and calibrated RF baselines
/// to the app's Documents directory so everything restores cleanly across launches.
final class PersistenceService {
    private let workspaceURL: URL
    private let ioQueue = DispatchQueue(label: "com.beyondsight.persistence", qos: .utility)
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.workspaceURL = docs.appendingPathComponent("beyond_sight_workspace.json")

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    func save(_ snapshot: SavedWorkspaceSnapshot) {
        let url = workspaceURL
        let enc = encoder
        ioQueue.async {
            do {
                let data = try enc.encode(snapshot)
                try data.write(to: url, options: .atomic)
            } catch {
                // Non-fatal persistence failure; keep live session running.
            }
        }
    }

    func load() -> SavedWorkspaceSnapshot? {
        guard FileManager.default.fileExists(atPath: workspaceURL.path) else { return nil }
        guard let data = try? Data(contentsOf: workspaceURL) else { return nil }
        return try? decoder.decode(SavedWorkspaceSnapshot.self, from: data)
    }

    func clear() {
        let url = workspaceURL
        ioQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
