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
    private let queue = DispatchQueue(label: "com.beyondsight.syncserver", qos: .utility)
    private let port: UInt16

    init(port: UInt16 = 8787) {
        self.port = port
    }

    func start() {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params, on: nwPort)
            listener.service = NWListener.Service(name: "BeyondSight", type: "_beyondsight._tcp")

            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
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

            listener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }

            listener.start(queue: queue)
            self.listener = listener
        } catch {
            DispatchQueue.main.async {
                self.isRunning = false
                self.serverURL = "Error: \(error.localizedDescription)"
            }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async {
            self.isRunning = false
            self.serverURL = "Stopped"
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self else {
                connection.cancel()
                return
            }
            let reqText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = reqText.split(separator: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.count >= 1 ? String(parts[0]) : "GET"
            let path = parts.count >= 2 ? String(parts[1]) : "/"

            let (statusCode, contentType, body): (String, String, Data)
            if path.hasPrefix("/live") {
                statusCode = "200 OK"
                contentType = "application/json; charset=utf-8"
                body = self.liveProvider?() ?? self.snapshotProvider?() ?? Data("{}".utf8)
            } else if path.hasPrefix("/snapshot") {
                statusCode = "200 OK"
                contentType = "application/json; charset=utf-8"
                body = self.snapshotProvider?() ?? Data("{}".utf8)
            } else if path.hasPrefix("/logs") {
                statusCode = "200 OK"
                contentType = "application/x-ndjson; charset=utf-8"
                body = self.logsProvider?() ?? Data()
            } else if path.hasPrefix("/clear") && (method == "POST" || method == "GET") {
                self.onClearLogs?()
                statusCode = "200 OK"
                contentType = "application/json; charset=utf-8"
                body = Data("{\"cleared\":true}\n".utf8)
            } else if path == "/" || path.hasPrefix("/status") {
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
