import Foundation

public struct DiscoveredDevice: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var host: String
    public var port: UInt16
    public var isManual: Bool
    public var isTLS: Bool
    public var lastConnected: Date?

    public init(
        id: String? = nil,
        name: String,
        host: String,
        port: UInt16 = 5555,
        isManual: Bool = false,
        isTLS: Bool = false,
        lastConnected: Date? = nil
    ) {
        self.id = id ?? "\(host):\(port)"
        self.name = name
        self.host = host
        self.port = port
        self.isManual = isManual
        self.isTLS = isTLS
        self.lastConnected = lastConnected
    }

    public var addressDisplay: String {
        "\(host):\(port)"
    }

    enum CodingKeys: String, CodingKey {
        case id, name, host, port, isManual, isTLS, lastConnected
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        host = try container.decode(String.self, forKey: .host)
        port = try container.decode(UInt16.self, forKey: .port)
        isManual = try container.decodeIfPresent(Bool.self, forKey: .isManual) ?? false
        isTLS = try container.decodeIfPresent(Bool.self, forKey: .isTLS) ?? false
        lastConnected = try container.decodeIfPresent(Date.self, forKey: .lastConnected)
    }
}
