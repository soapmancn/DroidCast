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
    @Published private(set) var isTLSPortError = false

    let playerView = H264PlayerUIView()

    private var connection: ADBConnection?
    private var session: ScrcpySession?
    private var eventTask: Task<Void, Never>?
    private var clipboardSequence: UInt64 = 1

    func connect(to device: DiscoveredDevice, maxSize: Int = 1280, bitRate: Int = 4_000_000) {
        disconnect()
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

                let events = try await scrcpy.start(
                    serverBinary: serverData,
                    maxSize: maxSize,
                    bitRate: bitRate,
                    maxFps: 60
                ) { [weak self] status in
                    Task { @MainActor in
                        self?.state = .connecting(status)
                    }
                }

                for await event in events {
                    if Task.isCancelled { break }
                    switch event {
                    case .connected(let config):
                        self.deviceName = config.deviceName
                        if config.initialWidth > 0 && config.initialHeight > 0 {
                            self.videoSize = CGSize(width: config.initialWidth, height: config.initialHeight)
                        }
                        self.state = .connected

                    case .videoFrame(let frame):
                        self.playerView.enqueue(frame)
                        if self.playerView.videoSize != self.videoSize {
                            self.videoSize = self.playerView.videoSize
                        }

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

    func disconnect() {
        eventTask?.cancel()
        eventTask = nil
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

    // MARK: - Touch & Key Controls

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
            // Non-ASCII (e.g. Chinese) uses scrcpy's set_clipboard + paste=true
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
        guard let session else { return }
        Task {
            try? await session.sendControl(msg)
        }
    }

    // MARK: - File Transfer

    func makeSyncClient() -> ADBSyncClient? {
        guard let connection else { return nil }
        return ADBSyncClient(connection: connection)
    }
}
