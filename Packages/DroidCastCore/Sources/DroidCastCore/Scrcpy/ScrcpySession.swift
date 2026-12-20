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
    case audioFrame(Data)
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
    private var audioStream: ADBStream?
    private var controlStream: ADBStream?

    private var shellLogTask: Task<Void, Never>?
    private var videoTask: Task<Void, Never>?
    private var audioTask: Task<Void, Never>?
    private var controlTask: Task<Void, Never>?
    private var isStopped = false
    private var shellExited = false
    private var lastServerLog = ""

    public init(connection: ADBConnection) {
        self.connection = connection
        let rand = UInt32.random(in: 0x1000_0000 ... 0x7FFF_FFFF)
        self.scidHex = String(format: "%08x", rand)
    }

    /// Pushes `scrcpy-server` (if needed), launches it via `app_process`, connects video, audio & control sockets,
    /// and returns an `AsyncStream` of video frames, PCM audio frames, and device clipboard events.
    public func start(
        serverBinary: Data,
        maxSize: Int = 0,
        bitRate: Int = 12_000_000,
        maxFps: Int = 120,
        videoCodec: ScrcpyVideoCodec = .h264,
        enableAudio: Bool = true,
        onStatus: (@Sendable (String) -> Void)? = nil,
        onVideoFrame: (@Sendable (ScrcpyVideoFrame) -> Void)? = nil,
        onAudioFrame: (@Sendable (Data) -> Void)? = nil
    ) async throws -> AsyncStream<ScrcpySessionEvent> {
        // 1. Clean any zombie scrcpy-server and check cached jar size (4s timeout).
        //    `[S]erver` keeps pkill from matching (and killing) this very `sh -c` command line,
        //    which previously swallowed the `stat` output and forced a re-push on every connect.
        //    No `input keyevent` here: it spawns a slow Java process and scrcpy already powers the screen on.
        let preCheckCmd = "pkill -f 'com.genymobile.scrcpy.[S]erver' 2>/dev/null; stat -c %s \(Self.serverRemotePath) 2>/dev/null || echo 0"
        let sizeStr = (try? await withTimeout(seconds: 4, label: "检查投屏服务超时") { [connection] in
            try await connection.shell(preCheckCmd)
        })?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
        if Int(sizeStr) != serverBinary.count {
            onStatus?("正在推送投屏服务到手机…")
            let sync = ADBSyncClient(connection: connection)
            try await sync.pushFile(data: serverBinary, remotePath: Self.serverRemotePath, mode: 0o100644)
        }

        // 2. Launch scrcpy-server in background shell stream (unlock high-FPS MediaCodec clocks; fall back if encoder rejects extra options)
        onStatus?("正在启动 scrcpy-server…")
        let preferredCodecOpts = "frame-rate=\(maxFps),operating-rate=\(maxFps),priority=0,i-frame-interval=3"
        let safeCodecOpts = "i-frame-interval=3"

        let vStream: ADBStream
        do {
            vStream = try await launchAndConnectVideo(
                maxSize: maxSize,
                bitRate: bitRate,
                maxFps: maxFps,
                videoCodec: videoCodec,
                codecOptions: preferredCodecOpts,
                enableAudio: enableAudio,
                onStatus: onStatus
            )
        } catch {
            // If server exited immediately, retry once with safe baseline codec options
            if shellExited {
                await shellStream?.close()
                shellLogTask?.cancel()
                vStream = try await launchAndConnectVideo(
                    maxSize: maxSize,
                    bitRate: bitRate,
                    maxFps: maxFps,
                    videoCodec: videoCodec,
                    codecOptions: safeCodecOpts,
                    enableAudio: enableAudio,
                    onStatus: onStatus
                )
            } else {
                throw error
            }
        }
        self.videoStream = vStream

        // 4. Connect audio socket (if enabled) BEFORE control socket (scrcpy accept order: video -> audio -> control)
        let socketDest = "localabstract:scrcpy_\(scidHex)"
        var aStream: ADBStream?
        if enableAudio {
            onStatus?("正在建立音频通道…")
            let audioSock = try await openSocketWithRetry(destination: socketDest)
            self.audioStream = audioSock
            aStream = audioSock
        }

        // 5. Connect control socket BEFORE reading device/codec meta
        onStatus?("正在建立控制通道…")
        let cStream = try await openSocketWithRetry(destination: socketDest)
        self.controlStream = cStream

        // 6. Now read 64-byte device name + 12-byte video codec meta
        onStatus?("正在等待视频流元数据…")
        let (nameData, codecMeta) = try await withTimeout(seconds: 6, label: "等待视频流元数据超时") {
            let name = try await vStream.readExact(64)
            let codec = try await vStream.readExact(12)
            return (name, codec)
        }
        let deviceName = String(data: nameData.prefix(while: { $0 != 0 }), encoding: .utf8) ?? "Android"

        let codecId = codecMeta.readUInt32BE(at: 0)
        let width = Int(codecMeta.readUInt32BE(at: 4))
        let height = Int(codecMeta.readUInt32BE(at: 8))
        let config = ScrcpyVideoConfig(deviceName: deviceName, codecId: codecId, initialWidth: width, initialHeight: height)

        return AsyncStream { continuation in
            continuation.yield(.connected(config))

            // Hot read loops run detached so every packet no longer hops back onto the ScrcpySession actor.
            self.videoTask = Task.detached(priority: .userInitiated) { [weak self] in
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
                        if let onVideoFrame {
                            onVideoFrame(frame)
                        } else {
                            continuation.yield(.videoFrame(frame))
                        }
                    }
                } catch {
                    let stopped = await self?.isStopped ?? true
                    continuation.yield(.disconnected(stopped ? nil : error))
                    continuation.finish()
                }
            }

            if let aStream {
                self.audioTask = Task.detached(priority: .userInitiated) {
                    do {
                        let audioCodecBytes = try await aStream.readExact(4)
                        let audioCodecId = audioCodecBytes.readUInt32BE(at: 0)
                        // 0 = disabled, 1 = error
                        if audioCodecId == 0 || audioCodecId == 1 {
                            return
                        }
                        while !Task.isCancelled {
                            let headerBytes = try await aStream.readExact(12)
                            let header = try ScrcpyVideoPacketHeader(headerData: headerBytes)
                            let payload = try await aStream.readExact(Int(header.payloadSize))
                            if !header.isConfig && !payload.isEmpty {
                                if let onAudioFrame {
                                    onAudioFrame(payload)
                                } else {
                                    continuation.yield(.audioFrame(payload))
                                }
                            }
                        }
                    } catch {
                        // Audio stream ended; keep video & control alive
                    }
                }
            }

            self.controlTask = Task.detached(priority: .userInitiated) {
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
            }
        }
    }

    private func launchAndConnectVideo(
        maxSize: Int,
        bitRate: Int,
        maxFps: Int,
        videoCodec: ScrcpyVideoCodec,
        codecOptions: String,
        enableAudio: Bool,
        onStatus: (@Sendable (String) -> Void)?
    ) async throws -> ADBStream {
        var args = [
            "CLASSPATH=\(Self.serverRemotePath)",
            "app_process", "/", "com.genymobile.scrcpy.Server", Self.serverVersion,
            "tunnel_forward=true",
            "control=true",
            "video_codec=\(videoCodec.rawValue)",
            "video_codec_options=\(codecOptions)",
            "max_size=\(maxSize)",
            "video_bit_rate=\(bitRate)",
            "max_fps=\(maxFps)",
            "stay_awake=true",
            "cleanup=false",
            "send_dummy_byte=true",
            "send_device_meta=true",
            "send_codec_meta=true",
            "send_frame_meta=true",
            "scid=\(scidHex)"
        ]
        if enableAudio {
            args.append("audio=true")
            args.append("audio_codec=raw")
        } else {
            args.append("audio=false")
        }

        let shell = try await connection.openStream(destination: "shell:\(args.joined(separator: " "))")
        self.shellStream = shell
        self.lastServerLog = ""
        self.shellExited = false
        self.shellLogTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let chunk = try await shell.readAvailable()
                    if chunk.isEmpty { break }
                    if let text = String(data: chunk, encoding: .utf8) {
                        await self?.appendServerLog(text)
                    }
                } catch {
                    break
                }
            }
            await self?.markShellExited()
        }

        onStatus?("正在建立视频通道…")
        let socketDest = "localabstract:scrcpy_\(scidHex)"
        let vStream = try await openSocketWithRetry(destination: socketDest)
        _ = try await withTimeout(seconds: 6, label: "等待视频通道响应超时") {
            try await vStream.readExact(1)
        }
        return vStream
    }

    private func appendServerLog(_ text: String) {
        if lastServerLog.count < 2048 {
            lastServerLog.append(text)
        }
    }

    private func markShellExited() {
        shellExited = true
    }

    private func withTimeout<T: Sendable>(seconds: TimeInterval, label: String, operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw ADBError.timeout(label)
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func openSocketWithRetry(destination: String, maxAttempts: Int = 150) async throws -> ADBStream {
        var lastError: Error = ADBError.streamOpenFailed("Could not open \(destination)")
        for _ in 0..<maxAttempts {
            if shellExited {
                let detail = lastServerLog.trimmingCharacters(in: .whitespacesAndNewlines)
                throw ADBError.streamOpenFailed(detail.isEmpty ? "scrcpy-server 已退出" : "scrcpy-server 启动失败: \(detail)")
            }
            do {
                return try await connection.openStream(destination: destination, timeoutSeconds: 3)
            } catch {
                lastError = error
                try await Task.sleep(nanoseconds: 40_000_000) // 40ms
            }
        }
        if !lastServerLog.isEmpty {
            throw ADBError.streamOpenFailed("\(lastError.localizedDescription)\nServer: \(lastServerLog.trimmingCharacters(in: .whitespacesAndNewlines))")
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
        shellLogTask?.cancel()
        videoTask?.cancel()
        audioTask?.cancel()
        controlTask?.cancel()
        shellLogTask = nil
        videoTask = nil
        audioTask = nil
        controlTask = nil
        await videoStream?.close()
        await audioStream?.close()
        await controlStream?.close()
        await shellStream?.close()
        videoStream = nil
        audioStream = nil
        controlStream = nil
        shellStream = nil
    }
}
