import Foundation
import CoreBluetooth
import BeyondSightPhysics

/// Raw observation from CoreBluetooth passive scanning.
struct BLEObservation: Sendable {
    let emitterID: String
    let name: String
    let vendor: String
    let kind: EmitterKind
    let rssi: Double
    let txPowerHint: Double?
    let timestamp: TimeInterval
}

/// Continuous passive 2.4 GHz BLE scanner using only normal iOS permissions (`NSBluetoothAlwaysUsageDescription`).
final class BLEScannerService: NSObject, ObservableObject {
    @Published private(set) var authorizationState: String = "Initializing"
    @Published private(set) var isScanning: Bool = false
    private(set) var packetsPerSecond: Double = 0.0

    var onObservation: ((BLEObservation) -> Void)?

    private var centralManager: CBCentralManager?
    private let queue = DispatchQueue(label: "com.beyondsight.ble", qos: .userInitiated)
    private var recentPacketTimestamps: [TimeInterval] = []
    private var timestampHead: Int = 0
    private var shouldScanWhenPoweredOn: Bool = false

    override init() {
        super.init()
        self.centralManager = CBCentralManager(delegate: self, queue: queue)
    }

    func startScanning() {
        queue.async { [weak self] in
            guard let self, let central = self.centralManager else { return }
            self.shouldScanWhenPoweredOn = true
            guard central.state == .poweredOn else { return }
            central.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            )
            DispatchQueue.main.async {
                self.isScanning = true
            }
        }
    }

    func stopScanning() {
        queue.async { [weak self] in
            guard let self, let central = self.centralManager else { return }
            self.shouldScanWhenPoweredOn = false
            central.stopScan()
            DispatchQueue.main.async {
                self.isScanning = false
                self.packetsPerSecond = 0.0
            }
        }
    }

    private func classifyDevice(
        name: String?,
        advertisementData: [String: Any]
    ) -> (displayName: String, vendor: String, kind: EmitterKind) {
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? name
        let mfgData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map { $0.uuidString.uppercased() } ?? []

        var vendor = "Unknown"
        var kind: EmitterKind = .unknown

        if let data = mfgData, data.count >= 2 {
            let companyID = UInt16(data[0]) | (UInt16(data[1]) << 8)
            switch companyID {
            case 0x004C:
                vendor = "Apple"
                kind = .appleDevice
            case 0x0075:
                vendor = "Samsung"
                kind = .smartTV
            case 0x00C4:
                vendor = "LG"
                kind = .smartTV
            case 0x00E0:
                vendor = "Google"
                kind = .smartSpeaker
            case 0x0171:
                vendor = "Amazon"
                kind = .smartSpeaker
            case 0x05A7:
                vendor = "Sonos"
                kind = .smartSpeaker
            case 0x009E:
                vendor = "Bose"
                kind = .smartSpeaker
            case 0x0310, 0x014B:
                vendor = "Philips Hue"
                kind = .smartLight
            case 0x03C1:
                vendor = "Ember"
                kind = .iotPlug
            case 0x06D0:
                vendor = "Levoit"
                kind = .iotPlug
            case 0x02E5:
                vendor = "Espressif"
                kind = .iotPlug
            case 0x0059:
                vendor = "Nordic IoT"
                kind = .iotPlug
            case 0x0006:
                vendor = "Microsoft"
                kind = .computer
            case 0x0087:
                vendor = "Garmin"
                kind = .wearable
            case 0x012D:
                vendor = "Sony"
                kind = .smartTV
            case 0x00D2:
                vendor = "Smart Bulb"
                kind = .smartLight
            default:
                vendor = String(format: "BLE 0x%04X", companyID)
            }
        }

        // Refine using well-known IoT BLE service UUIDs.
        if serviceUUIDs.contains("FFF6") {
            kind = .iotPlug
            if vendor == "Unknown" { vendor = "Matter IoT" }
        } else if serviceUUIDs.contains("FE0F") {
            kind = .smartLight
            vendor = "Philips Hue"
        } else if serviceUUIDs.contains("FD5A") {
            kind = .iotPlug
            if vendor == "Unknown" { vendor = "SmartThings" }
        }

        // Refine using advertised name hints (overrides misclassified vendor IDs).
        if let clean = localName?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty {
            let lower = clean.lowercased()
            if lower.contains("bose") {
                vendor = "Bose"
                kind = .smartSpeaker
            } else if lower.contains("ipad") || lower.contains("iphone") {
                vendor = "Apple"
                kind = .appleDevice
            } else if lower.contains("watch") || lower.contains("airpods") || lower.contains("band") || lower.contains("fitbit") {
                if lower.contains("apple") || lower.contains("airpods") { vendor = "Apple" }
                kind = .wearable
            } else if lower.contains("hue") || lower.contains("lamp") || lower.contains("bulb") || lower.contains("lifx") || lower.contains("light") || lower.contains("govee") {
                kind = .smartLight
            } else if lower.contains("tv") || lower.contains("oled") || lower.contains("bravia") || lower.contains("webos") || lower.contains("roku") || lower.contains("firetv") {
                kind = .smartTV
            } else if lower.contains("sonos") || lower.contains("homepod") || lower.contains("echo") || lower.contains("nest") || lower.contains("speaker") {
                kind = .smartSpeaker
            } else if lower.contains("plug") || lower.contains("switch") || lower.contains("matter") || lower.contains("esp") || lower.contains("aqara") || lower.contains("hub") || lower.contains("thermostat") || lower.contains("ember") || lower.contains("lap-") {
                kind = .iotPlug
            } else if lower.contains("eero") || lower.contains("orbi") || lower.contains("unifi") || lower.contains("router") || lower.contains("mesh") {
                kind = .routerBeacon
            } else if lower.contains("macbook") || lower.contains("imac") || lower.contains("desktop") || lower.contains("laptop") || lower.contains("computer") {
                kind = .computer
            }
            return (clean, vendor, kind)
        }

        let fallbackName = vendor == "Unknown" ? "RF Beacon" : "\(vendor) \(kind.rawValue)"
        return (fallbackName, vendor, kind)
    }
}

extension BLEScannerService: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let label: String
        switch central.state {
        case .poweredOn: label = "Bluetooth Ready"
        case .poweredOff: label = "Bluetooth Off"
        case .unauthorized: label = "Permission Denied"
        case .unsupported: label = "BLE Unsupported"
        case .resetting: label = "Resetting"
        case .unknown: label = "Initializing"
        @unknown default: label = "Unknown"
        }

        DispatchQueue.main.async {
            self.authorizationState = label
        }

        if central.state == .poweredOn && shouldScanWhenPoweredOn {
            central.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            )
            DispatchQueue.main.async {
                self.isScanning = true
            }
        } else if central.state != .poweredOn {
            DispatchQueue.main.async {
                self.isScanning = false
            }
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let rssiVal = RSSI.doubleValue
        // CoreBluetooth reports 127 when RSSI is unavailable.
        guard rssiVal < 0.0 && rssiVal > -115.0 else { return }

        let now = Date().timeIntervalSinceReferenceDate
        recentPacketTimestamps.append(now)
        let cutoff = now - 2.0
        while timestampHead < recentPacketTimestamps.count && recentPacketTimestamps[timestampHead] < cutoff {
            timestampHead += 1
        }
        if timestampHead > 128 {
            recentPacketTimestamps.removeFirst(timestampHead)
            timestampHead = 0
        }
        let pps = Double(recentPacketTimestamps.count - timestampHead) / 2.0

        let info = classifyDevice(name: peripheral.name, advertisementData: advertisementData)
        let txPower = (advertisementData[CBAdvertisementDataTxPowerLevelKey] as? NSNumber)?.doubleValue
        let shortSuffix = String(peripheral.identifier.uuidString.prefix(4))
        let displayName = info.displayName == "RF Beacon" ? "RF Beacon \(shortSuffix)" : info.displayName

        let obs = BLEObservation(
            emitterID: peripheral.identifier.uuidString,
            name: displayName,
            vendor: info.vendor,
            kind: info.kind,
            rssi: rssiVal,
            txPowerHint: txPower,
            timestamp: now
        )

        self.packetsPerSecond = pps
        DispatchQueue.main.async {
            self.onObservation?(obs)
        }
    }
}
