import Foundation
import SwiftUI
import UIKit
import DroidCastCore

@MainActor
final class RemoteControlViewModel: ObservableObject {
    enum ConnectionState: Equatable {
        case idle
        case connecting(String)
        case connected
        case error(String)
    }

    @Published private(set) var state: ConnectionState = .idle
    @Published private(set) var deviceName: String = "Android"
    @Published private(set) var videoSize: CGSize = CGSize(width: 1080, height: 2400)
    @Published var androidClipboard: String = ""
    @Published var isScreenOff = false
    @Published var isMuted = false
    @Published private(set) var isTLSPortError = false

    let playerView = H264PlayerUIView()

    private var connection: ADBConnection?
    private var session: ScrcpySession?
    private var eventTask: Task<Void, Never>?
    private var controlSenderTask: Task<Void, Never>?
    private var controlContinuation: AsyncStream<ScrcpyControlMessage>.Continuation?
    private let audioPlayer = PCMAudioPlayer()
    private var clipboardSequence: UInt64 = 1

    private var lastDevice: DiscoveredDevice?
    private var lastMaxSize: Int = 0
    private var lastBitRate: Int = 12_000_000
    private var lastMaxFps: Int = 120
    private var lastEnableAudio: Bool = true
    private var lastFrameAt: Date?

    init() {
        playerView.onVideoSizeChanged = { [weak self] newSize in
            self?.videoSize = newSize
        }
    }

    func connect(
        to device: DiscoveredDevice,
        maxSize: Int = 0,
        bitRate: Int = 12_000_000,
        maxFps: Int = 120,
        enableAudio: Bool = true,
        allowAutoRetry: Bool = true
    ) {
        disconnect()
        lastDevice = device
        lastMaxSize = maxSize
        lastBitRate = bitRate
        lastMaxFps = maxFps
        lastEnableAudio = enableAudio
        lastFrameAt = nil

        isTLSPortError = false
        deviceName = device.name
        state = .connecting("正在连接 \(device.addressDisplay)…")

        eventTask = Task {
            do {
                guard let serverURL = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil) else {
                    throw ADBError.connectionFailed("内置 scrcpy-server 资源缺失")
                }
                let serverData = try Data(contentsOf: serverURL)

                let keyPair = try ADBKeyPair.loadOrCreate(useKeychain: true)
                let conn = ADBConnection(host: device.host, port: device.port, keyPair: keyPair)
                self.connection = conn

                try await conn.connect(timeoutSeconds: 45) { [weak self] status in
                    Task { @MainActor in
                        self?.state = .connecting(status)
                    }
                }

                state = .connecting("正在启动投屏服务…")
                let scrcpy = ScrcpySession(connection: conn)
                self.session = scrcpy

                let (ctrlStream, ctrlCont) = AsyncStream.makeStream(of: ScrcpyControlMessage.self)
                self.controlContinuation = ctrlCont
                self.controlSenderTask = Task { [weak scrcpy] in
                    for await msg in ctrlStream {
                        if Task.isCancelled { break }
                        try? await scrcpy?.sendControl(msg)
                    }
                }

                let events = try await scrcpy.start(
                    serverBinary: serverData,
                    maxSize: maxSize,
                    bitRate: bitRate,
                    maxFps: maxFps,
                    enableAudio: enableAudio
                ) { [weak self] status in
                    Task { @MainActor in
                        self?.state = .connecting(status)
                    }
                }

                if enableAudio {
                    audioPlayer.setMuted(isMuted)
                    audioPlayer.start()
                }

                for await event in events {
                    if Task.isCancelled { break }
                    switch event {
                    case .connected(let config):
                        self.deviceName = config.deviceName
                        if config.initialWidth > 0 && config.initialHeight > 0 {
                            let newSize = CGSize(width: config.initialWidth, height: config.initialHeight)
                            self.videoSize = newSize
                            self.playerView.videoSize = newSize
                        }
                        self.state = .connected

                    case .videoFrame(let frame):
                        self.lastFrameAt = Date()
                        self.playerView.enqueue(frame)

                    case .audioFrame(let pcm):
                        self.audioPlayer.enqueuePCM16(pcm)

                    case .clipboardUpdated(let text):
                        self.androidClipboard = text
                        UIPasteboard.general.string = text

                    case .disconnected(let err):
                        if let err {
                            self.state = .error(err.localizedDescription)
                        } else {
                            self.state = .idle
                        }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    if allowAutoRetry && Self.shouldAutoRetryOnColdWake(error) {
                        self.state = .connecting("设备唤醒中，正在自动重连…")
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        if !Task.isCancelled {
                            self.connect(
                                to: device,
                                maxSize: maxSize,
                                bitRate: bitRate,
                                maxFps: maxFps,
                                enableAudio: enableAudio,
                                allowAutoRetry: false
                            )
                        }
                        return
                    }
                    if case ADBError.tlsRequired = error {
                        self.isTLSPortError = true
                    } else if case ADBError.tlsPairingRequired = error {
                        self.isTLSPortError = true
                    }
                    self.state = .error(error.localizedDescription)
                }
            }
        }
    }

    private static func shouldAutoRetryOnColdWake(_ error: Error) -> Bool {
        switch error {
        case ADBError.timeout, ADBError.streamClosed, ADBError.streamOpenFailed, ADBError.connectionClosed:
            return true
        default:
            return false
        }
    }

    func handleForegroundReturn() {
        guard let device = lastDevice else { return }
        playerView.recoverAfterForeground()
        if lastEnableAudio {
            audioPlayer.restartIfNeeded()
        }

        switch state {
        case .error, .idle:
            connect(to: device, maxSize: lastMaxSize, bitRate: lastBitRate, maxFps: lastMaxFps, enableAudio: lastEnableAudio)
        case .connected:
            let checkTime = Date()
            if !isScreenOff {
                sendControl(.setScreenPowerMode(.normal))
            }
            Task {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled else { return }
                if let last = self.lastFrameAt, last >= checkTime {
                    return
                }
                if case .connected = self.state {
                    self.connect(to: device, maxSize: self.lastMaxSize, bitRate: self.lastBitRate, maxFps: self.lastMaxFps, enableAudio: self.lastEnableAudio)
                }
            }
        case .connecting:
            break
        }
    }

    func disconnect() {
        eventTask?.cancel()
        eventTask = nil
        controlContinuation?.finish()
        controlContinuation = nil
        controlSenderTask?.cancel()
        controlSenderTask = nil
        audioPlayer.stop()

        let currentSession = session
        let currentConn = connection
        session = nil
        connection = nil
        playerView.flush()
        state = .idle

        Task {
            await currentSession?.stop()
            await currentConn?.disconnect()
        }
    }

    // MARK: - Touch, Audio & Key Controls

    func toggleMute() {
        isMuted.toggle()
        audioPlayer.setMuted(isMuted)
    }

    func sendTouch(action: AndroidMotionAction, x: Int32, y: Int32) {
        let w = UInt16(max(1, Int(videoSize.width)))
        let h = UInt16(max(1, Int(videoSize.height)))
        let pressure: Float = (action == .up) ? 0.0 : 1.0
        sendControl(.injectTouch(
            action: action,
            pointerId: ScrcpyControlMessage.pointerIdGenericFinger,
            x: x,
            y: y,
            width: w,
            height: h,
            pressure: pressure
        ))
    }

    func pressKey(_ keyCode: AndroidKeyCode) {
        if keyCode == .back {
            sendControl(.backOrScreenOn(action: .down))
            sendControl(.backOrScreenOn(action: .up))
        } else {
            sendControl(.injectKeycode(action: .down, keycode: keyCode.rawValue))
            sendControl(.injectKeycode(action: .up, keycode: keyCode.rawValue))
        }
    }

    func toggleScreenPower() {
        isScreenOff.toggle()
        sendControl(.setScreenPowerMode(isScreenOff ? .off : .normal))
    }

    func rotateDevice() {
        sendControl(.rotateDevice)
    }

    func expandNotifications() {
        sendControl(.expandNotificationPanel)
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        if text.allSatisfy({ $0.isASCII }) {
            sendControl(.injectText(text))
        } else {
            clipboardSequence &+= 1
            sendControl(.setClipboard(sequence: clipboardSequence, paste: true, text: text))
        }
    }

    func syncClipboardToAndroid(_ text: String, paste: Bool = false) {
        guard !text.isEmpty else { return }
        clipboardSequence &+= 1
        sendControl(.setClipboard(sequence: clipboardSequence, paste: paste, text: text))
    }

    func fetchAndroidClipboard() {
        sendControl(.getClipboard(copyKey: .none))
    }

    private func sendControl(_ msg: ScrcpyControlMessage) {
        controlContinuation?.yield(msg)
    }

    // MARK: - File Transfer

    func makeSyncClient() -> ADBSyncClient? {
        guard let connection else { return nil }
        return ADBSyncClient(connection: connection)
    }
}
