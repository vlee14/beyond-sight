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
    private let stateQueue = DispatchQueue(label: "com.beyondsight.csi", qos: .utility)

    deinit {
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        session.finishTasksAndInvalidate()
    }

    func connect(urlString: String) {
        guard let url = URL(string: urlString), url.scheme == "ws" || url.scheme == "wss" else {
            DispatchQueue.main.async {
                self.statusMessage = "Invalid WebSocket URL"
            }
            return
        }

        stateQueue.async { [weak self] in
            guard let self else { return }
            self.webSocketTask?.cancel(with: .goingAway, reason: nil)
            let task = self.session.webSocketTask(with: url)
            self.webSocketTask = task
            DispatchQueue.main.async {
                self.isConnected = false
                self.statusMessage = "Connecting…"
            }
            task.resume()
            task.sendPing { [weak self, weak task] error in
                self?.stateQueue.async {
                    guard let self, let task, self.webSocketTask === task else { return }
                    if let error {
                        DispatchQueue.main.async {
                            self.isConnected = false
                            self.statusMessage = "Bridge error: \(error.localizedDescription)"
                        }
                    } else {
                        DispatchQueue.main.async {
                            self.isConnected = true
                            self.statusMessage = "Listening on \(url.host ?? urlString)"
                        }
                    }
                }
            }
            self.receiveNext(task: task)
        }
    }

    func disconnect() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.webSocketTask?.cancel(with: .goingAway, reason: nil)
            self.webSocketTask = nil
            DispatchQueue.main.async {
                self.isConnected = false
                self.statusMessage = "Disconnected"
            }
        }
    }

    private func receiveNext(task: URLSessionWebSocketTask) {
        task.receive { [weak self, weak task] result in
            guard let self, let task else { return }
            self.stateQueue.async {
                guard self.webSocketTask === task else { return }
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

                    if let data = payloadData, let packet = try? JSONDecoder().decode(CSIPacket.self, from: data) {
                        DispatchQueue.main.async {
                            self.isConnected = true
                            self.receivedPacketCount += 1
                            self.lastSubcarrierAmplitudes = packet.amplitudes
                            self.onPacket?(packet)
                        }
                    }
                    self.receiveNext(task: task)

                case .failure(let error):
                    self.webSocketTask = nil
                    DispatchQueue.main.async {
                        self.isConnected = false
                        self.statusMessage = "Bridge closed: \(error.localizedDescription)"
                    }
                }
            }
        }
    }
}
