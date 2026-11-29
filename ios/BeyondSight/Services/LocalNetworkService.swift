import Foundation
import Network
import BeyondSightPhysics

struct LocalIoTDevice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let serviceType: String
    let kind: EmitterKind
    var lastRTTMillis: Double?
}

/// Discovers Wi-Fi / LAN IoT devices via Bonjour (mDNS) using only `NSLocalNetworkUsageDescription`.
/// Helps identify smart-home RF sources in the room without requiring restricted Wi-Fi entitlements.
final class LocalNetworkService: ObservableObject {
    @Published private(set) var discoveredDevices: [LocalIoTDevice] = []
    @Published private(set) var isBrowsing: Bool = false

    private var browsers: [NWBrowser] = []
    private var browsingActive: Bool = false
    private let queue = DispatchQueue(label: "com.beyondsight.mdns", qos: .utility)

    deinit {
        for browser in browsers {
            browser.cancel()
        }
    }

    private let serviceTypes: [(type: String, kind: EmitterKind)] = [
        ("_hap._tcp", .iotPlug),
        ("_matter._tcp", .iotPlug),
        ("_hue._tcp", .smartLight),
        ("_sonos._tcp", .smartSpeaker),
        ("_googlecast._tcp", .smartTV),
        ("_airplay._tcp", .smartSpeaker),
        ("_esphomelib._tcp", .espCSI)
    ]

    func startBrowsing() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.browsingActive = true
            DispatchQueue.main.async {
                self.isBrowsing = true
            }

            for entry in self.serviceTypes {
                let descriptor = NWBrowser.Descriptor.bonjour(type: entry.type, domain: "local.")
                let params = NWParameters()
                params.includePeerToPeer = true
                let browser = NWBrowser(for: descriptor, using: params)

                browser.browseResultsChangedHandler = { [weak self] results, _ in
                    guard let self, self.browsingActive else { return }
                    var found: [LocalIoTDevice] = []
                    for result in results {
                        if case let .service(name, type, _, _) = result.endpoint {
                            let id = "\(name)::\(type)"
                            found.append(
                                LocalIoTDevice(
                                    id: id,
                                    name: name,
                                    serviceType: type,
                                    kind: entry.kind,
                                    lastRTTMillis: nil
                                )
                            )
                        }
                    }
                    DispatchQueue.main.async {
                        guard self.isBrowsing else { return }
                        self.mergeDevices(found, forServiceType: entry.type)
                    }
                }

                browser.start(queue: self.queue)
                self.browsers.append(browser)
            }
        }
    }

    func stopBrowsing() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    private func stopOnQueue() {
        browsingActive = false
        for browser in browsers {
            browser.cancel()
        }
        browsers.removeAll()
        DispatchQueue.main.async {
            self.isBrowsing = false
        }
    }

    private func mergeDevices(_ incoming: [LocalIoTDevice], forServiceType serviceType: String) {
        var existing = discoveredDevices.filter { $0.serviceType != serviceType }
        existing.append(contentsOf: incoming)
        discoveredDevices = existing.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
