import Foundation

public struct ScrcpyVideoConfig: Sendable {
    public let deviceName: String
    public let codecId: UInt32
    public let initialWidth: Int
    public let initialHeight: Int
}

public enum ScrcpySessionEvent: Sendable {
    case connected(ScrcpyVideoConfig)
    case videoFrame(ScrcpyVideoFrame)
    case clipboardUpdated(String)
    case disconnected(Error?)
}

public actor ScrcpySession {
    public static let serverRemotePath = "/data/local/tmp/scrcpy-server.jar"
    public static let serverVersion = "2.7"

    private let connection: ADBConnection
    private let scidHex: String

    private var shellStream: ADBStream?
    private var videoStream: ADBStream?
    private var controlStream: ADBStream?

    private var videoTask: Task<Void, Never>?
    private var controlTask: Task<Void, Never>?
    private var isStopped = false

    public init(connection: ADBConnection) {
        self.connection = connection
        let rand = UInt32.random(in: 0x1000_0000 ... 0x7FFF_FFFF)
        self.scidHex = String(format: "%08x", rand)
    }

    /// Pushes `scrcpy-server`, launches it via `app_process`, connects video & control sockets,
    /// and returns an `AsyncStream` of video frames and device clipboard events.
    public func start(
        serverBinary: Data,
        maxSize: Int = 1280,
        bitRate: Int = 4_000_000,
        maxFps: Int = 60,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> AsyncStream<ScrcpySessionEvent> {
        // 1. Push scrcpy-server.jar to /data/local/tmp/scrcpy-server.jar
        onStatus?("正在推送投屏服务到手机…")
        let sync = ADBSyncClient(connection: connection)
        try await sync.pushFile(data: serverBinary, remotePath: Self.serverRemotePath, mode: 0o100644)

        // 2. Launch scrcpy-server in background shell stream
        onStatus?("正在启动 scrcpy-server…")
        let cmd = [
            "CLASSPATH=\(Self.serverRemotePath)",
            "app_process", "/", "com.genymobile.scrcpy.Server", Self.serverVersion,
            "tunnel_forward=true",
            "audio=false",
            "control=true",
            "video_codec=h264",
            "video_codec_options=i-frame-interval=1",
            "max_size=\(maxSize)",
            "video_bit_rate=\(bitRate)",
            "max_fps=\(maxFps)",
            "cleanup=true",
            "send_dummy_byte=true",
            "send_device_meta=true",
            "send_codec_meta=true",
            "send_frame_meta=true",
            "scid=\(scidHex)"
        ].joined(separator: " ")

        let shell = try await connection.openStream(destination: "shell:\(cmd)")
        self.shellStream = shell

        // 3. Connect video socket and read ONLY the 1 dummy byte first
        onStatus?("正在建立视频通道…")
        let socketDest = "localabstract:scrcpy_\(scidHex)"
        let vStream = try await openSocketWithRetry(destination: socketDest)
        self.videoStream = vStream
        _ = try await vStream.readExact(1)

        // 4. Connect control socket BEFORE reading device/codec meta (scrcpy-server waits for control socket first)
        onStatus?("正在建立控制通道…")
        let cStream = try await openSocketWithRetry(destination: socketDest)
        self.controlStream = cStream

        // 5. Now read 64-byte device name + 12-byte codec meta from video socket
        onStatus?("正在等待视频流元数据…")
        let nameData = try await vStream.readExact(64)
        let deviceName = String(data: nameData.prefix(while: { $0 != 0 }), encoding: .utf8) ?? "Android"

        let codecMeta = try await vStream.readExact(12)
        let codecId = codecMeta.readUInt32BE(at: 0)
        let width = Int(codecMeta.readUInt32BE(at: 4))
        let height = Int(codecMeta.readUInt32BE(at: 8))
        let config = ScrcpyVideoConfig(deviceName: deviceName, codecId: codecId, initialWidth: width, initialHeight: height)

        return AsyncStream { continuation in
            continuation.yield(.connected(config))

            self.videoTask = Task { [weak self] in
                guard let self else { return }
                do {
                    while !Task.isCancelled {
                        let headerBytes = try await vStream.readExact(12)
                        let header = try ScrcpyVideoPacketHeader(headerData: headerBytes)
                        let payload = try await vStream.readExact(Int(header.payloadSize))
                        let frame = ScrcpyVideoFrame(
                            isConfig: header.isConfig,
                            isKeyFrame: header.isKeyFrame,
                            ptsMicroseconds: header.pts,
                            annexBData: payload
                        )
                        continuation.yield(.videoFrame(frame))
                    }
                } catch {
                    let stopped = await self.isStopped
                    continuation.yield(.disconnected(stopped ? nil : error))
                    continuation.finish()
                }
            }

            self.controlTask = Task { [weak self] in
                guard let self else { return }
                var rxBuffer = Data()
                while !Task.isCancelled {
                    do {
                        let chunk = try await cStream.readAvailable()
                        if chunk.isEmpty { break }
                        rxBuffer.append(chunk)
                        while let msg = ScrcpyDeviceMessage.parse(from: &rxBuffer) {
                            if case let .clipboard(text) = msg {
                                continuation.yield(.clipboardUpdated(text))
                            }
                        }
                    } catch {
                        break
                    }
                }
                _ = self // keep weak ref pattern consistent
            }
        }
    }

    private func openSocketWithRetry(destination: String, maxAttempts: Int = 20) async throws -> ADBStream {
        var lastError: Error = ADBError.streamOpenFailed("Could not open \(destination)")
        for _ in 0..<maxAttempts {
            do {
                return try await connection.openStream(destination: destination)
            } catch {
                lastError = error
                try await Task.sleep(nanoseconds: 150_000_000) // 150ms
            }
        }
        throw lastError
    }

    public func sendControl(_ message: ScrcpyControlMessage) async throws {
        guard let controlStream else {
            throw ADBError.streamClosed
        }
        try await controlStream.write(message.serialize())
    }

    public func stop() async {
        isStopped = true
        videoTask?.cancel()
        controlTask?.cancel()
        videoTask = nil
        controlTask = nil
        await videoStream?.close()
        await controlStream?.close()
        await shellStream?.close()
        videoStream = nil
        controlStream = nil
        shellStream = nil
    }
}
