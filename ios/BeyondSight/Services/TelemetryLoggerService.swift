import Foundation
import BeyondSightPhysics

/// Lightweight structured JSONL flight recorder capturing live BLE observations,
/// AR poses, emitter arrangement updates, and RTI motion peaks for offline PC debugging.
final class TelemetryLoggerService: ObservableObject {
    @Published private(set) var isRecording: Bool = true
    @Published private(set) var eventCount: Int = 0
    private(set) var lastEventSummary: String = "Recorder ready"

    private let queue = DispatchQueue(label: "com.beyondsight.telemetry", qos: .utility)
    private var recordingEnabled: Bool = true
    private var lastPublishedCountTs: TimeInterval = 0
    private var lines: [String] = []
    private let maxLines: Int = 6000
    private let encoder: JSONEncoder

    init() {
        let enc = JSONEncoder()
        enc.outputFormatting = []
        self.encoder = enc
    }

    func setRecording(_ enabled: Bool) {
        queue.async { [weak self] in
            self?.recordingEnabled = enabled
        }
        DispatchQueue.main.async {
            self.isRecording = enabled
        }
    }

    func clear() {
        queue.async { [weak self] in
            guard let self else { return }
            self.lines.removeAll()
            self.lastPublishedCountTs = 0
            DispatchQueue.main.async {
                self.eventCount = 0
                self.lastEventSummary = "Logs cleared"
            }
        }
    }

    func logBLE(
        emitterID: String,
        name: String,
        vendor: String,
        kind: String,
        rssi: Double,
        txPower: Double?,
        phonePos: Point2D,
        imuStill: Bool
    ) {
        struct BLEEvent: Codable {
            let type: String
            let ts: TimeInterval
            let id: String
            let name: String
            let vendor: String
            let kind: String
            let rssi: Double
            let tx: Double?
            let rxX: Double
            let rxY: Double
            let still: Bool
        }
        let evt = BLEEvent(
            type: "ble",
            ts: Date().timeIntervalSince1970,
            id: emitterID,
            name: name,
            vendor: vendor,
            kind: kind,
            rssi: rssi,
            tx: txPower,
            rxX: phonePos.x,
            rxY: phonePos.y,
            still: imuStill
        )
        appendEncoded(evt, summary: "BLE \(name) \(Int(rssi)) dBm")
    }

    func logArrangementUpdate(
        emitterID: String,
        name: String,
        mobility: EmitterMobility,
        position: Point2D?,
        reason: String
    ) {
        struct ArrEvent: Codable {
            let type: String
            let ts: TimeInterval
            let id: String
            let name: String
            let mobility: String
            let x: Double?
            let y: Double?
            let reason: String
        }
        let evt = ArrEvent(
            type: "arrangement",
            ts: Date().timeIntervalSince1970,
            id: emitterID,
            name: name,
            mobility: mobility.rawValue,
            x: position?.x,
            y: position?.y,
            reason: reason
        )
        appendEncoded(evt, summary: "\(name): \(mobility.rawValue)")
    }

    func logRTISummary(frame: RTIFrame, topLinks: [RFLinkState]) {
        struct LinkDigest: Codable {
            let id: String
            let name: String
            let rssi: Double
            let base: Double
            let atten: Double
            let std: Double
            let z: Double
            let walls: Int
        }
        struct RTIEvent: Codable {
            let type: String
            let ts: TimeInterval
            let mode: String
            let maxIntensity: Double
            let peakX: Double?
            let peakY: Double?
            let throughWall: Bool
            let linkCount: Int
            let topLinks: [LinkDigest]
        }
        let digests = topLinks.prefix(5).map {
            LinkDigest(
                id: $0.emitterID,
                name: $0.emitterName,
                rssi: $0.rawRSSI,
                base: $0.baselineRSSI,
                atten: $0.attenuationDB,
                std: $0.rollingVariance.squareRoot(),
                z: $0.motionZScore,
                walls: $0.wallCrossings
            )
        }
        let evt = RTIEvent(
            type: "rti",
            ts: Date().timeIntervalSince1970,
            mode: frame.mode.rawValue,
            maxIntensity: frame.maxIntensity,
            peakX: frame.peakPosition?.x,
            peakY: frame.peakPosition?.y,
            throughWall: frame.throughWallDetected,
            linkCount: frame.activeLinkCount,
            topLinks: digests
        )
        appendEncoded(evt, summary: String(format: "RTI peak %.2f (%d links)", frame.maxIntensity, frame.activeLinkCount))
    }

    /// Returns all logged events formatted as newline-delimited JSON (JSONL).
    func exportJSONL() -> Data {
        var joined = ""
        queue.sync {
            joined = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        }
        return Data(joined.utf8)
    }

    private func appendEncoded<T: Encodable>(_ value: T, summary: String) {
        queue.async { [weak self] in
            guard let self, self.recordingEnabled else { return }
            guard let data = try? self.encoder.encode(value),
                  let line = String(data: data, encoding: .utf8) else { return }
            self.lines.append(line)
            if self.lines.count > self.maxLines {
                self.lines.removeFirst(self.lines.count - self.maxLines)
            }
            let now = Date().timeIntervalSinceReferenceDate
            if now - self.lastPublishedCountTs >= 0.5 {
                self.lastPublishedCountTs = now
                let count = self.lines.count
                DispatchQueue.main.async {
                    self.eventCount = count
                    self.lastEventSummary = summary
                }
            }
        }
    }
}
