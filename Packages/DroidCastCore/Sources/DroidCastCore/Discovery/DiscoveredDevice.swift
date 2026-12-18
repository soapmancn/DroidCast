import Foundation

public struct DiscoveredDevice: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var host: String
    public var port: UInt16
    public var isManual: Bool
    public var lastConnected: Date?

    public init(
        id: String? = nil,
        name: String,
        host: String,
        port: UInt16 = 5555,
        isManual: Bool = false,
        lastConnected: Date? = nil
    ) {
        self.id = id ?? "\(host):\(port)"
        self.name = name
        self.host = host
        self.port = port
        self.isManual = isManual
        self.lastConnected = lastConnected
    }

    public var addressDisplay: String {
        "\(host):\(port)"
    }
}
