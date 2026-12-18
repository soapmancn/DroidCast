import Foundation

public struct ADBFileEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let path: String
    public let mode: UInt32
    public let size: UInt32
    public let modifiedAt: Date

    public var isDirectory: Bool {
        (mode & 0xF000) == 0x4000
    }

    public var isSymlink: Bool {
        (mode & 0xF000) == 0xA000
    }

    public init(name: String, path: String, mode: UInt32, size: UInt32, modifiedTime: UInt32) {
        self.id = path
        self.name = name
        self.path = path
        self.mode = mode
        self.size = size
        self.modifiedAt = Date(timeIntervalSince1970: TimeInterval(modifiedTime))
    }
}

public enum ADBSyncCodec {
    public static func encodeRequest(tag: String, path: String) -> Data {
        let pathData = path.data(using: .utf8) ?? Data()
        var out = Data(capacity: 8 + pathData.count)
        out.append(contentsOf: tag.utf8.prefix(4))
        out.appendLittleEndian(UInt32(pathData.count))
        out.append(pathData)
        return out
    }

    public static func encodeDataChunk(_ chunk: Data) -> Data {
        var out = Data(capacity: 8 + chunk.count)
        out.append(contentsOf: "DATA".utf8)
        out.appendLittleEndian(UInt32(chunk.count))
        out.append(chunk)
        return out
    }

    public static func encodeDone(mtime: UInt32) -> Data {
        var out = Data(capacity: 8)
        out.append(contentsOf: "DONE".utf8)
        out.appendLittleEndian(mtime)
        return out
    }

    public static func encodeQuit() -> Data {
        var out = Data(capacity: 8)
        out.append(contentsOf: "QUIT".utf8)
        out.appendLittleEndian(UInt32(0))
        return out
    }
}

public final class ADBSyncClient: Sendable {
    private let connection: ADBConnection

    public init(connection: ADBConnection) {
        self.connection = connection
    }

    public func listDirectory(_ path: String) async throws -> [ADBFileEntry] {
        let normalized = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        let stream = try await connection.openStream(destination: "sync:")
        defer { Task { await stream.close() } }

        try await stream.write(ADBSyncCodec.encodeRequest(tag: "LIST", path: normalized))

        var entries: [ADBFileEntry] = []
        while true {
            let tagData = try await stream.readExact(4)
            let tag = String(data: tagData, encoding: .ascii) ?? ""
            if tag == "DENT" {
                let meta = try await stream.readExact(16)
                let mode = meta.readUInt32LE(at: 0)
                let size = meta.readUInt32LE(at: 4)
                let mtime = meta.readUInt32LE(at: 8)
                let nameLen = Int(meta.readUInt32LE(at: 12))
                let nameData = try await stream.readExact(nameLen)
                let name = String(data: nameData, encoding: .utf8) ?? ""
                if name != "." && name != ".." && !name.isEmpty {
                    let childPath = normalized == "/" ? "/\(name)" : "\(normalized)/\(name)"
                    entries.append(ADBFileEntry(name: name, path: childPath, mode: mode, size: size, modifiedTime: mtime))
                }
            } else if tag == "DONE" {
                _ = try await stream.readExact(16)
                break
            } else if tag == "FAIL" {
                let lenData = try await stream.readExact(4)
                let errLen = Int(lenData.readUInt32LE(at: 0))
                let errData = try await stream.readExact(errLen)
                let msg = String(data: errData, encoding: .utf8) ?? "LIST failed"
                throw ADBError.syncError(msg)
            } else {
                throw ADBError.syncError("Unexpected sync LIST tag: \(tag)")
            }
        }

        try? await stream.write(ADBSyncCodec.encodeQuit())
        return entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public func pushFile(data: Data, remotePath: String, mode: UInt32 = 0o100644, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let stream = try await connection.openStream(destination: "sync:")
        defer { Task { await stream.close() } }

        let spec = "\(remotePath),\(mode)"
        try await stream.write(ADBSyncCodec.encodeRequest(tag: "SEND", path: spec))

        let maxChunk = 64 * 1024
        var offset = 0
        let total = max(1, data.count)
        while offset < data.count {
            let end = min(offset + maxChunk, data.count)
            let chunk = Data(data[offset..<end])
            try await stream.write(ADBSyncCodec.encodeDataChunk(chunk))
            offset = end
            progress?(Double(offset) / Double(total))
        }

        let mtime = UInt32(Date().timeIntervalSince1970)
        try await stream.write(ADBSyncCodec.encodeDone(mtime: mtime))

        let respTagData = try await stream.readExact(4)
        let respTag = String(data: respTagData, encoding: .ascii) ?? ""
        if respTag == "OKAY" {
            _ = try await stream.readExact(4)
            progress?(1.0)
        } else if respTag == "FAIL" {
            let lenData = try await stream.readExact(4)
            let errLen = Int(lenData.readUInt32LE(at: 0))
            let errData = try await stream.readExact(errLen)
            let msg = String(data: errData, encoding: .utf8) ?? "SEND failed"
            throw ADBError.syncError(msg)
        } else {
            throw ADBError.syncError("Unexpected sync SEND response: \(respTag)")
        }

        try? await stream.write(ADBSyncCodec.encodeQuit())
    }

    public func pullFile(remotePath: String, expectedSize: UInt32 = 0, progress: (@Sendable (Double) -> Void)? = nil) async throws -> Data {
        let stream = try await connection.openStream(destination: "sync:")
        defer { Task { await stream.close() } }

        try await stream.write(ADBSyncCodec.encodeRequest(tag: "RECV", path: remotePath))

        var result = Data()
        if expectedSize > 0 {
            result.reserveCapacity(Int(expectedSize))
        }

        while true {
            let tagData = try await stream.readExact(4)
            let tag = String(data: tagData, encoding: .ascii) ?? ""
            if tag == "DATA" {
                let lenData = try await stream.readExact(4)
                let len = Int(lenData.readUInt32LE(at: 0))
                let chunk = try await stream.readExact(len)
                result.append(chunk)
                if expectedSize > 0 {
                    progress?(min(1.0, Double(result.count) / Double(expectedSize)))
                }
            } else if tag == "DONE" {
                _ = try await stream.readExact(4)
                progress?(1.0)
                break
            } else if tag == "FAIL" {
                let lenData = try await stream.readExact(4)
                let errLen = Int(lenData.readUInt32LE(at: 0))
                let errData = try await stream.readExact(errLen)
                let msg = String(data: errData, encoding: .utf8) ?? "RECV failed"
                throw ADBError.syncError(msg)
            } else {
                throw ADBError.syncError("Unexpected sync RECV tag: \(tag)")
            }
        }

        try? await stream.write(ADBSyncCodec.encodeQuit())
        return result
    }
}
