import Foundation
import AVFoundation

/// Low-latency 48kHz stereo PCM audio player for scrcpy `audio_codec=raw` streams.
final class PCMAudioPlayer {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let queue = DispatchQueue(label: "com.droidcast.audio.pcm", qos: .userInteractive)

    private var isStarted = false
    private var pendingBuffers = 0
    private var muted = false
    private var suspended = false
    private var recordingAudioTap: (([Float]) -> Void)?

    func setRecordingAudioTap(_ tap: (([Float]) -> Void)?) {
        queue.async { [weak self] in
            self?.recordingAudioTap = tap
        }
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.suspended else { return }
            self.startEngineIfNeeded()
        }
    }

    func setSuspended(_ isSuspended: Bool) {
        if isSuspended {
            queue.sync {
                self.suspended = true
                self.playerNode.stop()
                self.engine.stop()
                self.pendingBuffers = 0
                self.isStarted = false
            }
        } else {
            queue.async { [weak self] in
                self?.suspended = false
            }
        }
    }

    func setMuted(_ isMuted: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.muted = isMuted
            self.playerNode.volume = isMuted ? 0.0 : 1.0
        }
    }

    func enqueuePCM16(_ data: Data) {
        queue.async { [weak self] in
            guard let self, !self.suspended else { return }
            if !self.isStarted {
                self.startEngineIfNeeded()
            }
            guard self.isStarted else { return }
            if !self.engine.isRunning {
                try? self.engine.start()
                if !self.playerNode.isPlaying {
                    self.playerNode.play()
                }
            }

            // Drop excess queued buffers to keep audio latency under ~80ms
            if self.pendingBuffers > 6 {
                return
            }

            let frameCount = data.count / 4 // 2 channels * 2 bytes (Int16)
            guard frameCount > 0 else { return }

            if let tap = self.recordingAudioTap {
                var mono = [Float](repeating: 0, count: frameCount)
                let monoScale: Float = 0.5 / 32768.0
                data.withUnsafeBytes { raw in
                    let int16Ptr = raw.bindMemory(to: Int16.self)
                    for i in 0..<frameCount {
                        let l = Float(Int16(littleEndian: int16Ptr[i * 2]))
                        let r = Float(Int16(littleEndian: int16Ptr[i * 2 + 1]))
                        mono[i] = (l + r) * monoScale
                    }
                }
                tap(mono)
            }

            guard let buffer = AVAudioPCMBuffer(pcmFormat: self.format, frameCapacity: AVAudioFrameCount(frameCount)) else {
                return
            }
            buffer.frameLength = AVAudioFrameCount(frameCount)

            guard let left = buffer.floatChannelData?[0],
                  let right = buffer.floatChannelData?[1] else {
                return
            }

            data.withUnsafeBytes { raw in
                let int16Ptr = raw.bindMemory(to: Int16.self)
                let scale: Float = 1.0 / 32768.0
                for i in 0..<frameCount {
                    left[i] = Float(Int16(littleEndian: int16Ptr[i * 2])) * scale
                    right[i] = Float(Int16(littleEndian: int16Ptr[i * 2 + 1])) * scale
                }
            }

            self.pendingBuffers += 1
            self.playerNode.scheduleBuffer(buffer) { [weak self] in
                self?.queue.async {
                    guard let self else { return }
                    self.pendingBuffers = max(0, self.pendingBuffers - 1)
                }
            }
            if !self.playerNode.isPlaying {
                self.playerNode.play()
            }
        }
    }

    func restartIfNeeded() {
        queue.async { [weak self] in
            guard let self, !self.suspended else { return }
            if !self.isStarted {
                self.startEngineIfNeeded()
                return
            }
            if !self.engine.isRunning {
                let session = AVAudioSession.sharedInstance()
                if session.category != .playAndRecord {
                    try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                }
                try? session.setActive(true)
                try? self.engine.start()
            }
            if !self.playerNode.isPlaying {
                self.playerNode.play()
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.playerNode.stop()
            self.engine.stop()
            self.pendingBuffers = 0
            self.isStarted = false
        }
    }

    private func startEngineIfNeeded() {
        guard !isStarted else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playAndRecord {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try session.setPreferredSampleRate(48_000)
            try session.setPreferredIOBufferDuration(0.01)
            try session.setActive(true)

            if engine.attachedNodes.contains(playerNode) == false {
                engine.attach(playerNode)
                engine.connect(playerNode, to: engine.mainMixerNode, format: format)
            }
            playerNode.volume = muted ? 0.0 : 1.0
            try engine.start()
            playerNode.play()
            isStarted = true
        } catch {
            isStarted = false
        }
    }
}
