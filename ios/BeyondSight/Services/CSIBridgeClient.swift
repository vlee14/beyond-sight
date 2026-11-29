import Foundation
import BeyondSightPhysics

/// Optional Tier-2 WebSocket client for ingesting real Wi-Fi CSI streams from ESP32-S3 nodes
/// or a companion laptop bridge (`ws://<host>:<port>/csi`), mapping them directly into Beyond Sight's RTI engine.
final class CSIBridgeClient: ObservableObject {
    @Published private(set) var isConnected: Bool = false
    @Published private(set) var statusMessage: String = "Disconnected"
    @Published private(set) var receivedPacketCount: Int = 0
    @Published private(set) var lastSubcarrierAmplitudes: [Double] = []

    var onPacket: ((CSIPacket) -> Void)?

    private var webSocketTask: URLSessionWebSocketTask?
    private let session = URLSession(configuration: .default)
    private let decoder = JSONDecoder()

    func connect(urlString: String) {
        disconnect()
        guard let url = URL(string: urlString), url.scheme == "ws" || url.scheme == "wss" else {
            DispatchQueue.main.async {
                self.statusMessage = "Invalid WebSocket URL"
            }
            return
        }

        let task = session.webSocketTask(with: url)
        self.webSocketTask = task
        DispatchQueue.main.async {
            self.statusMessage = "Connecting…"
        }
        task.resume()
        DispatchQueue.main.async {
            self.isConnected = true
            self.statusMessage = "Listening on \(url.host ?? urlString)"
        }
        receiveNext()
    }

    func disconnect() {
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        DispatchQueue.main.async {
            self.isConnected = false
            self.statusMessage = "Disconnected"
        }
    }

    private func receiveNext() {
        webSocketTask?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                var payloadData: Data?
                switch message {
                case .string(let text):
                    payloadData = text.data(using: .utf8)
                case .data(let data):
                    payloadData = data
                @unknown default:
                    break
                }

                if let data = payloadData, let packet = try? self.decoder.decode(CSIPacket.self, from: data) {
                    DispatchQueue.main.async {
                        self.receivedPacketCount += 1
                        self.lastSubcarrierAmplitudes = packet.amplitudes
                        self.onPacket?(packet)
                    }
                }
                self.receiveNext()

            case .failure(let error):
                DispatchQueue.main.async {
                    self.isConnected = false
                    self.statusMessage = "Bridge closed: \(error.localizedDescription)"
                }
            }
        }
    }
}
