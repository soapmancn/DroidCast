import Foundation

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
    /// Splits an H.264 Annex-B byte stream (supporting both 3-byte `00 00 01` and 4-byte `00 00 00 01` start codes)
    /// into raw NAL unit payloads (without start codes).
    public static func splitNALUnits(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let count = bytes.count
        var nalus: [Data] = []
        var i = 0
        var currentStart: Int?

        while i < count {
            var startCodeLen = 0
            if i + 3 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                startCodeLen = 4
            } else if i + 2 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                startCodeLen = 3
            }

            if startCodeLen > 0 {
                if let start = currentStart, start < i {
                    nalus.append(Data(bytes[start..<i]))
                }
                i += startCodeLen
                currentStart = i
            } else {
                i += 1
            }
        }

        if let start = currentStart, start < count {
            nalus.append(Data(bytes[start..<count]))
        }
        return nalus
    }

    /// Extracts SPS (type 7) and PPS (type 8) NAL units from an Annex-B config packet.
    public static func extractSPSPPS(from configData: Data) -> (sps: Data?, pps: Data?) {
        var sps: Data?
        var pps: Data?
        for nalu in splitNALUnits(configData) {
            guard let first = nalu.first else { continue }
            let nalType = first & 0x1F
            if nalType == 7 {
                sps = nalu
            } else if nalType == 8 {
                pps = nalu
            }
        }
        return (sps, pps)
    }

    /// Converts Annex-B NAL units into 4-byte big-endian length-prefixed AVCC format for VideoToolbox / AVSampleBufferDisplayLayer.
    public static func convertToAVCC(_ annexBData: Data) -> Data {
        let nalus = splitNALUnits(annexBData)
        var out = Data()
        for nalu in nalus {
            guard let first = nalu.first else { continue }
            let nalType = first & 0x1F
            // Skip SPS/PPS inside frame buffers if already handled via CMFormatDescription
            if nalType == 7 || nalType == 8 { continue }
            out.appendBigEndian(UInt32(nalu.count))
            out.append(nalu)
        }
        return out
    }
}
