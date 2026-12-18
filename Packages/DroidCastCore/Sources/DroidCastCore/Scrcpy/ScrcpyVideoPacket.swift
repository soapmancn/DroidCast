import Foundation

public enum ScrcpyVideoCodec: String, Sendable, CaseIterable {
    case h264 = "h264"
    case h265 = "h265"
}

public struct ScrcpyVideoPacketHeader: Sendable, Equatable {
    public static let flagConfig: UInt64 = 1 << 63
    public static let flagKeyFrame: UInt64 = 1 << 62
    public static let ptsMask: UInt64 = flagKeyFrame - 1

    public let isConfig: Bool
    public let isKeyFrame: Bool
    public let pts: UInt64
    public let payloadSize: UInt32

    public init(headerData: Data) throws {
        guard headerData.count == 12 else {
            throw ADBError.invalidPacket("Scrcpy packet header must be 12 bytes")
        }
        let ptsFlags = headerData.readUInt64BE(at: 0)
        self.payloadSize = headerData.readUInt32BE(at: 8)
        self.isConfig = (ptsFlags & Self.flagConfig) != 0
        self.isKeyFrame = (ptsFlags & Self.flagKeyFrame) != 0
        self.pts = isConfig ? 0 : (ptsFlags & Self.ptsMask)
    }
}

public struct ScrcpyVideoFrame: Sendable {
    public let isConfig: Bool
    public let isKeyFrame: Bool
    public let ptsMicroseconds: UInt64
    public let annexBData: Data

    public init(isConfig: Bool, isKeyFrame: Bool, ptsMicroseconds: UInt64, annexBData: Data) {
        self.isConfig = isConfig
        self.isKeyFrame = isKeyFrame
        self.ptsMicroseconds = ptsMicroseconds
        self.annexBData = annexBData
    }
}

public enum H264AnnexBParser {
    /// Single-pass zero-copy Annex-B parser for H.264: extracts SPS/PPS (if present) and converts slice NALUs to 4-byte length-prefixed AVCC.
    public static func parseH264Frame(_ data: Data) -> (sps: Data?, pps: Data?, avcc: Data) {
        var sps: Data?
        var pps: Data?
        var avcc = Data()
        avcc.reserveCapacity(data.count + 16)

        forEachNALUnit(in: data) { ptr, count in
            guard count > 0 else { return }
            let nalType = ptr[0] & 0x1F
            if nalType == 7 {
                sps = Data(bytes: ptr, count: count)
            } else if nalType == 8 {
                pps = Data(bytes: ptr, count: count)
            } else {
                var lenBE = UInt32(count).bigEndian
                withUnsafeBytes(of: &lenBE) { avcc.append(contentsOf: $0) }
                avcc.append(ptr, count: count)
            }
        }
        return (sps, pps, avcc)
    }

    /// Single-pass zero-copy Annex-B parser for HEVC (H.265): extracts VPS/SPS/PPS (if present) and converts slice NALUs to 4-byte length-prefixed HVCC.
    public static func parseHEVCFrame(_ data: Data) -> (vps: Data?, sps: Data?, pps: Data?, hvcc: Data) {
        var vps: Data?
        var sps: Data?
        var pps: Data?
        var hvcc = Data()
        hvcc.reserveCapacity(data.count + 16)

        forEachNALUnit(in: data) { ptr, count in
            guard count > 0 else { return }
            let nalType = (ptr[0] >> 1) & 0x3F
            if nalType == 32 {
                vps = Data(bytes: ptr, count: count)
            } else if nalType == 33 {
                sps = Data(bytes: ptr, count: count)
            } else if nalType == 34 {
                pps = Data(bytes: ptr, count: count)
            } else {
                var lenBE = UInt32(count).bigEndian
                withUnsafeBytes(of: &lenBE) { hvcc.append(contentsOf: $0) }
                hvcc.append(ptr, count: count)
            }
        }
        return (vps, sps, pps, hvcc)
    }

    /// Iterates Annex-B NAL units (3-byte `00 00 01` or 4-byte `00 00 00 01`) in a single pass with zero intermediate copies.
    private static func forEachNALUnit(in data: Data, body: (UnsafePointer<UInt8>, Int) -> Void) {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            var i = 0
            var currentStart: Int?

            while i < count {
                var startCodeLen = 0
                if i + 2 < count && base[i] == 0 && base[i + 1] == 0 {
                    if base[i + 2] == 1 {
                        startCodeLen = 3
                    } else if i + 3 < count && base[i + 2] == 0 && base[i + 3] == 1 {
                        startCodeLen = 4
                    }
                }

                if startCodeLen > 0 {
                    if let start = currentStart, start < i {
                        body(base.advanced(by: start), i - start)
                    }
                    i += startCodeLen
                    currentStart = i
                } else {
                    i += 1
                }
            }

            if let start = currentStart, start < count {
                body(base.advanced(by: start), count - start)
            }
        }
    }

    /// Compatibility helper for existing callers/tests.
    public static func splitNALUnits(_ data: Data) -> [Data] {
        var nalus: [Data] = []
        forEachNALUnit(in: data) { ptr, count in
            nalus.append(Data(bytes: ptr, count: count))
        }
        return nalus
    }

    /// Extracts SPS (type 7) and PPS (type 8) NAL units from an Annex-B config packet.
    public static func extractSPSPPS(from configData: Data) -> (sps: Data?, pps: Data?) {
        let parsed = parseH264Frame(configData)
        return (parsed.sps, parsed.pps)
    }

    /// Converts Annex-B NAL units into 4-byte big-endian length-prefixed AVCC format.
    public static func convertToAVCC(_ annexBData: Data) -> Data {
        parseH264Frame(annexBData).avcc
    }
}
