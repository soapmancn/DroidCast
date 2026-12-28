import Foundation
import Network
import DroidCastCore

@MainActor
final class LANDiscoveryService: ObservableObject {
    @Published private(set) var discoveredDevices: [DiscoveredDevice] = []
    @Published private(set) var pairingDevices: [DiscoveredDevice] = []
    @Published var savedDevices: [DiscoveredDevice] = []
    @Published private(set) var isScanning = false

    private var browsers: [NWBrowser] = []
    private let queue = DispatchQueue(label: "com.droidcast.lan.discovery")
    private let savedKey = "com.droidcast.savedDevices"

    init() {
        loadSavedDevices()
    }

    func startScanning() {
        stopScanning()
        isScanning = true
        discoveredDevices = []
        pairingDevices = []

        let serviceTypes = ["_adb._tcp", "_adb-tls-connect._tcp", "_adb-tls-pairing._tcp"]
        for type in serviceTypes {
            let params = NWParameters()
            params.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: type, domain: "local."), using: params)
            let isTLSService = (type == "_adb-tls-connect._tcp")
            let isPairingService = (type == "_adb-tls-pairing._tcp")
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                Task { @MainActor in
                    self?.handleResults(results, isTLS: isTLSService, isPairing: isPairingService)
                }
            }
            browser.start(queue: queue)
            browsers.append(browser)
        }
    }

    func stopScanning() {
        for browser in browsers {
            browser.cancel()
        }
        browsers.removeAll()
        isScanning = false
    }

    private func handleResults(_ results: Set<NWBrowser.Result>, isTLS: Bool, isPairing: Bool) {
        if isPairing && results.isEmpty {
            pairingDevices = []
        }
        for result in results {
            if case let .service(name, _, _, _) = result.endpoint {
                resolveEndpoint(result.endpoint, displayName: name, isTLS: isTLS, isPairing: isPairing)
            }
        }
    }

    private func resolveEndpoint(_ endpoint: NWEndpoint, displayName: String, isTLS: Bool, isPairing: Bool) {
        let params = NWParameters.tcp
        if let ipOptions = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }
        let conn = NWConnection(to: endpoint, using: params)
        conn.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                if let inner = conn.currentPath?.remoteEndpoint,
                   case let .hostPort(host, port) = inner {
                    let hostStr = Self.cleanHost(host)
                    let portVal = port.rawValue
                    Task { @MainActor in
                        let dev = DiscoveredDevice(
                            name: displayName,
                            host: hostStr,
                            port: portVal,
                            isManual: false,
                            isTLS: isTLS
                        )
                        if isPairing {
                            self?.upsertPairing(dev)
                        } else {
                            self?.upsertDiscovered(dev)
                        }
                    }
                }
                conn.cancel()
            } else if case .failed = state {
                conn.cancel()
            }
        }
        conn.start(queue: queue)
    }

    nonisolated private static func cleanHost(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let addr):
            return "\(addr)".components(separatedBy: "%").first ?? "\(addr)"
        case .ipv6(let addr):
            return "\(addr)".components(separatedBy: "%").first ?? "\(addr)"
        case .name(let name, _):
            return name
        @unknown default:
            return "\(host)"
        }
    }

    private func upsertDiscovered(_ device: DiscoveredDevice) {
        if let idx = discoveredDevices.firstIndex(where: { $0.id == device.id || (!$0.isManual && $0.name == device.name && $0.isTLS == device.isTLS) }) {
            discoveredDevices[idx] = device
        } else {
            discoveredDevices.append(device)
        }

        // Auto-rebind saved wireless-debugging devices when Android assigns a new random port
        if let savedIdx = savedDevices.firstIndex(where: { saved in
            guard !saved.isManual && saved.isTLS == device.isTLS else { return false }
            return saved.name == device.name || saved.host == device.host
        }) {
            let saved = savedDevices[savedIdx]
            if saved.host != device.host || saved.port != device.port {
                savedDevices[savedIdx] = DiscoveredDevice(
                    name: device.name,
                    host: device.host,
                    port: device.port,
                    isManual: false,
                    isTLS: device.isTLS,
                    lastConnected: saved.lastConnected
                )
                persistSavedDevices()
            }
        }
    }

    func resolveLatestEndpoint(for device: DiscoveredDevice) -> DiscoveredDevice {
        if let exact = discoveredDevices.first(where: { $0.id == device.id }) {
            return exact
        }
        if !device.isManual,
           let matched = discoveredDevices.first(where: { $0.isTLS == device.isTLS && ($0.name == device.name || $0.host == device.host) }) {
            return DiscoveredDevice(
                name: matched.name,
                host: matched.host,
                port: matched.port,
                isManual: false,
                isTLS: matched.isTLS,
                lastConnected: device.lastConnected
            )
        }
        return device
    }

    func isDeviceOnline(_ device: DiscoveredDevice) -> Bool {
        discoveredDevices.contains { discovered in
            if discovered.id == device.id { return true }
            if !device.isManual && discovered.isTLS == device.isTLS {
                return discovered.name == device.name || discovered.host == device.host
            }
            return false
        }
    }

    private func upsertPairing(_ device: DiscoveredDevice) {
        if let idx = pairingDevices.firstIndex(where: { $0.id == device.id }) {
            pairingDevices[idx] = device
        } else {
            pairingDevices.append(device)
        }
    }

    // MARK: - Saved Devices

    func saveDevice(_ device: DiscoveredDevice) {
        var updated = device
        updated.lastConnected = Date()
        if let idx = savedDevices.firstIndex(where: { existing in
            if existing.id == updated.id { return true }
            return !existing.isManual && !updated.isManual && existing.isTLS == updated.isTLS && existing.name == updated.name
        }) {
            savedDevices[idx] = updated
        } else {
            savedDevices.insert(updated, at: 0)
        }
        persistSavedDevices()
    }

    func removeSavedDevice(at offsets: IndexSet) {
        savedDevices.remove(atOffsets: offsets)
        persistSavedDevices()
    }

    func removeSavedDevice(_ device: DiscoveredDevice) {
        savedDevices.removeAll { $0.id == device.id }
        persistSavedDevices()
    }

    private func loadSavedDevices() {
        guard let data = UserDefaults.standard.data(forKey: savedKey),
              let decoded = try? JSONDecoder().decode([DiscoveredDevice].self, from: data) else {
            return
        }
        savedDevices = decoded
    }

    private func persistSavedDevices() {
        if let encoded = try? JSONEncoder().encode(savedDevices) {
            UserDefaults.standard.set(encoded, forKey: savedKey)
        }
    }
}
