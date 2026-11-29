import Foundation
import Network
import Darwin

/// Embedded local Wi-Fi HTTP telemetry server (`NWListener` on port 8787) so you can run
/// `python tools/fetch_logs.py http://<iphone-ip>:8787` from your PC to fetch live snapshots
/// and flight-recorder logs for debugging and algorithm tuning.
final class LocalSyncServer: ObservableObject {
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var serverURL: String = "Stopped"
    @Published private(set) var requestsServed: Int = 0

    var statusProvider: (() -> Data)?
    var liveProvider: (() -> Data)?
    var snapshotProvider: (() -> Data)?
    var logsProvider: (() -> Data)?
    var onClearLogs: (() -> Void)?

    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private let queue = DispatchQueue(label: "com.beyondsight.syncserver", qos: .utility)
    private let port: UInt16

    init(port: UInt16 = 8787) {
        self.port = port
    }

    deinit {
        listener?.cancel()
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            guard let nwPort = NWEndpoint.Port(rawValue: self.port) else { return }
            do {
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                let newListener = try NWListener(using: params, on: nwPort)
                newListener.service = NWListener.Service(name: "BeyondSight", type: "_beyondsight._tcp")

                newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                    guard let self, let newListener, self.listener === newListener else { return }
                    switch state {
                    case .ready:
                        let ip = Self.wifiIPv4Address() ?? "iphone.local"
                        DispatchQueue.main.async {
                            self.isRunning = true
                            self.serverURL = "http://\(ip):\(self.port)"
                        }
                    case .failed, .cancelled:
                        DispatchQueue.main.async {
                            self.isRunning = false
                            self.serverURL = "Stopped"
                        }
                    default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn)
                }

                self.listener = newListener
                newListener.start(queue: self.queue)
            } catch {
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.serverURL = "Error: \(error.localizedDescription)"
                }
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    private func stopOnQueue() {
        listener?.cancel()
        listener = nil
        for conn in activeConnections.values {
            conn.cancel()
        }
        activeConnections.removeAll()
        DispatchQueue.main.async {
            self.isRunning = false
            self.serverURL = "Stopped"
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        let connID = ObjectIdentifier(connection)
        activeConnections[connID] = connection
        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state {
                self?.activeConnections.removeValue(forKey: connID)
            } else if case .failed = state {
                self?.activeConnections.removeValue(forKey: connID)
            }
        }
        connection.start(queue: queue)

        // Read timeout so stalled clients or port scanners cannot leak connections
        let timeoutWork = DispatchWorkItem { [weak self, weak connection] in
            guard let connection else { return }
            connection.cancel()
            self?.activeConnections.removeValue(forKey: connID)
        }
        queue.asyncAfter(deadline: .now() + 5.0, execute: timeoutWork)

        receiveHeaders(connection: connection, buffer: Data(), timeoutWork: timeoutWork)
    }

    private func receiveHeaders(connection: NWConnection, buffer: Data, timeoutWork: DispatchWorkItem) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else {
                timeoutWork.cancel()
                connection.cancel()
                return
            }
            if error != nil {
                timeoutWork.cancel()
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let chunk = data, !chunk.isEmpty {
                accumulated.append(chunk)
            }
            let headerEnd = Data("\r\n\r\n".utf8)
            let hasCompleteHeaders = accumulated.range(of: headerEnd) != nil
            if !hasCompleteHeaders && !isComplete && accumulated.count < 16384 {
                self.receiveHeaders(connection: connection, buffer: accumulated, timeoutWork: timeoutWork)
                return
            }
            timeoutWork.cancel()
            guard !accumulated.isEmpty, let reqText = String(data: accumulated, encoding: .utf8) else {
                connection.cancel()
                return
            }

            let firstLine = reqText.split(separator: "\r\n", maxSplits: 1).first ?? ""
            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2 else {
                connection.cancel()
                return
            }
            let method = String(parts[0])
            let rawPath = String(parts[1])
            let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

            if method == "OPTIONS" {
                let preflight =
                    "HTTP/1.1 204 No Content\r\n" +
                    "Access-Control-Allow-Origin: *\r\n" +
                    "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n" +
                    "Access-Control-Allow-Headers: Content-Type\r\n" +
                    "Content-Length: 0\r\n" +
                    "Connection: close\r\n\r\n"
                connection.send(content: Data(preflight.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            let (statusCode, contentType, body): (String, String, Data)
            if path == "/live" && method == "GET" {
                statusCode = "200 OK"
                contentType = "application/json; charset=utf-8"
                body = self.liveProvider?() ?? self.snapshotProvider?() ?? Data("{}".utf8)
            } else if path == "/snapshot" && method == "GET" {
                statusCode = "200 OK"
                contentType = "application/json; charset=utf-8"
                body = self.snapshotProvider?() ?? Data("{}".utf8)
            } else if path == "/logs" && method == "GET" {
                statusCode = "200 OK"
                contentType = "application/x-ndjson; charset=utf-8"
                body = self.logsProvider?() ?? Data()
            } else if path == "/clear" && method == "POST" {
                self.onClearLogs?()
                statusCode = "200 OK"
                contentType = "application/json; charset=utf-8"
                body = Data("{\"cleared\":true}\n".utf8)
            } else if (path == "/" || path == "/status") && method == "GET" {
                statusCode = "200 OK"
                contentType = "application/json; charset=utf-8"
                body = self.statusProvider?() ?? Data("{\"ok\":true}\n".utf8)
            } else {
                statusCode = "404 Not Found"
                contentType = "application/json; charset=utf-8"
                body = Data("{\"error\":\"not found\"}\n".utf8)
            }

            let headers =
                "HTTP/1.1 \(statusCode)\r\n" +
                "Content-Type: \(contentType)\r\n" +
                "Content-Length: \(body.count)\r\n" +
                "Access-Control-Allow-Origin: *\r\n" +
                "Connection: close\r\n\r\n"

            var response = Data(headers.utf8)
            response.append(body)

            connection.send(content: response, completion: .contentProcessed { _ in
                connection.cancel()
            })

            DispatchQueue.main.async {
                self.requestsServed += 1
            }
        }
    }

    /// Reads the device's primary Wi-Fi (`en0`) IPv4 address via BSD `getifaddrs`.
    static func wifiIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallbackIP: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            if let sa = interface.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let res = getnameinfo(
                    sa,
                    socklen_t(sa.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if res == 0 {
                    let ip = String(cString: hostname)
                    if name == "en0" {
                        return ip
                    } else if name.hasPrefix("en") && !ip.hasPrefix("169.254") && ip != "127.0.0.1" {
                        fallbackIP = ip
                    }
                }
            }
            ptr = interface.ifa_next
        }
        return fallbackIP
    }
}
