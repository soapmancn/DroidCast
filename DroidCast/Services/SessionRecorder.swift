import Foundation
import AVFoundation
import CoreMedia
import Photos
import os

enum RecordingMode: String, Codable, Equatable {
    case screen
    case audio
}

struct RecordingItem: Identifiable, Hashable {
    let id: String
    let url: URL
    let mode: RecordingMode
    let createdAt: Date
    let duration: TimeInterval
    let fileSize: Int64
}

@MainActor
final class RecordingsStore: ObservableObject {
    static let shared = RecordingsStore()

    @Published private(set) var items: [RecordingItem] = []

    var recordingsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Recordings", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private init() {
        reload()
    }

    func reload() {
        Task { @MainActor in
            _ = await reloadAsync()
        }
    }

    @discardableResult
    func reloadAsync() async -> [RecordingItem] {
        let dir = recordingsDirectory
        let loaded = await Task.detached(priority: .utility) { () -> [RecordingItem] in
            let fm = FileManager.default
            guard let urls = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else {
                return []
            }

            var result: [RecordingItem] = []
            for url in urls {
                let ext = url.pathExtension.lowercased()
                let mode: RecordingMode
                if ext == "mp4" {
                    mode = .screen
                } else if ext == "m4a" {
                    mode = .audio
                } else {
                    continue
                }

                let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
                let createdAt = values?.creationDate ?? values?.contentModificationDate ?? Date()
                let fileSize = Int64(values?.fileSize ?? 0)
                let asset = AVURLAsset(url: url)
                let durCM = (try? await asset.load(.duration)) ?? .zero
                let duration = durCM.isNumeric && durCM.seconds.isFinite ? max(0, durCM.seconds) : 0

                result.append(RecordingItem(
                    id: url.lastPathComponent,
                    url: url,
                    mode: mode,
                    createdAt: createdAt,
                    duration: duration,
                    fileSize: fileSize
                ))
            }

            result.sort { $0.createdAt > $1.createdAt }
            return result
        }.value

        self.items = loaded
        return loaded
    }

    func delete(_ item: RecordingItem) {
        try? FileManager.default.removeItem(at: item.url)
        items.removeAll { $0.id == item.id }
    }

    func delete(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let targets = items.filter { ids.contains($0.id) }
        for item in targets {
            try? FileManager.default.removeItem(at: item.url)
        }
        items.removeAll { ids.contains($0.id) }
    }

    var totalFileSize: Int64 {
        items.reduce(0) { $0 + $1.fileSize }
    }

    @discardableResult
    func rename(_ item: RecordingItem, to newBaseName: String) -> Bool {
        let cleaned = newBaseName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\n", with: " ")
        guard !cleaned.isEmpty else { return false }

        let ext = item.url.pathExtension
        let newFilename = ext.isEmpty ? cleaned : "\(cleaned).\(ext)"
        let dstURL = item.url.deletingLastPathComponent().appendingPathComponent(newFilename)
        guard dstURL != item.url else { return true }
        guard !FileManager.default.fileExists(atPath: dstURL.path) else { return false }

        do {
            try FileManager.default.moveItem(at: item.url, to: dstURL)
            reload()
            return true
        } catch {
            return false
        }
    }

    func saveVideoToPhotos(url: URL) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return false
        }
        return await withCheckedContinuation { cont in
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { success, _ in
                cont.resume(returning: success)
            }
        }
    }
}

// MARK: - Thread-Safe Audio Ring Buffer

private final class FloatRingBuffer {
    private var lock = os_unfair_lock()
    private var ring: [Float]
    private var readIdx = 0
    private var writeIdx = 0
    private var count = 0

    init(capacity: Int = 24_000) {
        self.ring = [Float](repeating: 0, count: capacity)
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        readIdx = 0
        writeIdx = 0
        count = 0
        os_unfair_lock_unlock(&lock)
    }

    func push(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        os_unfair_lock_lock(&lock)
        let cap = ring.count
        for s in samples {
            if count >= cap {
                readIdx = (readIdx + 1) % cap
                count -= 1
            }
            ring[writeIdx] = s
            writeIdx = (writeIdx + 1) % cap
            count += 1
        }
        os_unfair_lock_unlock(&lock)
    }

    func pushInt16(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        let scale: Float = 1.0 / 32768.0
        os_unfair_lock_lock(&lock)
        let cap = ring.count
        for s in samples {
            if count >= cap {
                readIdx = (readIdx + 1) % cap
                count -= 1
            }
            ring[writeIdx] = Float(s) * scale
            writeIdx = (writeIdx + 1) % cap
            count += 1
        }
        os_unfair_lock_unlock(&lock)
    }

    func pop(count reqCount: Int, into dest: UnsafeMutablePointer<Float>) {
        os_unfair_lock_lock(&lock)
        let cap = ring.count
        let avail = min(reqCount, count)
        for i in 0..<avail {
            dest[i] = ring[readIdx]
            readIdx = (readIdx + 1) % cap
        }
        count -= avail
        os_unfair_lock_unlock(&lock)

        if avail < reqCount {
            for i in avail..<reqCount {
                dest[i] = 0
            }
        }
    }
}

// MARK: - Fallback Local Mic Capture (when ESP32 VoiceBridge is inactive)

private final class FallbackMicCapture {
    private let queue = DispatchQueue(label: "com.droidcast.recorder.mic", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var isRunning = false
    private var resamplePhase: Double = 0
    private var prevSample: Float = 0
    private var hasPrev = false

    func start(
        onSamples: @escaping ([Float]) -> Void,
        onSessionChanged: (() -> Void)? = nil
    ) {
        queue.async { [weak self] in
            guard let self, !self.isRunning else { return }
            AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
                guard granted else { return }
                self?.queue.async {
                    self?.startLocked(onSamples: onSamples, onSessionChanged: onSessionChanged)
                }
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    private func startLocked(
        onSamples: @escaping ([Float]) -> Void,
        onSessionChanged: (() -> Void)?
    ) {
        guard !isRunning else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            // Never overwrite an active .voiceChat call session owned by VoiceBridgeClient
            guard session.mode != .voiceChat else { return }
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers]
            )
            try? session.setPreferredSampleRate(48_000)
            try session.setPreferredIOBufferDuration(0.01)
            try session.setActive(true)

            let eng = AVAudioEngine()
            let input = eng.inputNode
            resamplePhase = 0
            prevSample = 0
            hasPrev = false

            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
                self?.processBuffer(buffer, onSamples: onSamples)
            }
            eng.prepare()
            try eng.start()
            engine = eng
            isRunning = true
            onSessionChanged?()
        } catch {
            stopLocked()
        }
    }

    private func stopLocked() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        isRunning = false
        resamplePhase = 0
        prevSample = 0
        hasPrev = false
    }

    private func processBuffer(_ buffer: AVAudioPCMBuffer, onSamples: @escaping ([Float]) -> Void) {
        let frameCount = Int(buffer.frameLength)
        let inRate = buffer.format.sampleRate
        guard frameCount > 0, inRate > 0 else { return }

        let chCount = max(1, Int(buffer.format.channelCount))
        let isInterleaved = buffer.format.isInterleaved
        var mono = [Float](repeating: 0, count: frameCount)

        if let floatData = buffer.floatChannelData {
            let ch0 = floatData[0]
            if isInterleaved && chCount > 1 {
                for i in 0..<frameCount {
                    mono[i] = ch0[i * chCount]
                }
            } else {
                mono.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress?.update(from: ch0, count: frameCount)
                }
            }
        } else if let int16Data = buffer.int16ChannelData {
            let ch0 = int16Data[0]
            let scale: Float = 1.0 / 32768.0
            if isInterleaved && chCount > 1 {
                for i in 0..<frameCount {
                    mono[i] = Float(ch0[i * chCount]) * scale
                }
            } else {
                for i in 0..<frameCount {
                    mono[i] = Float(ch0[i]) * scale
                }
            }
        } else {
            return
        }

        let targetRate = 48_000.0
        if abs(inRate - targetRate) < 1.0 {
            onSamples(mono)
            prevSample = mono[frameCount - 1]
            hasPrev = true
            return
        }

        if !hasPrev {
            prevSample = mono[0]
            hasPrev = true
        }
        let step = inRate / targetRate
        guard step > 0 else { return }

        var pos = resamplePhase
        let totalIn = Double(frameCount)
        var resampled: [Float] = []
        resampled.reserveCapacity(Int(totalIn / step) + 2)

        while pos < totalIn {
            let idx = Int(floor(pos))
            let frac = Float(pos - Double(idx))
            let s0: Float
            let s1: Float
            if idx <= 0 {
                s0 = prevSample
                s1 = mono[0]
            } else if idx < frameCount {
                s0 = mono[idx - 1]
                s1 = mono[idx]
            } else {
                s0 = mono[frameCount - 1]
                s1 = mono[frameCount - 1]
            }
            resampled.append(s0 + (s1 - s0) * frac)
            pos += step
        }

        resamplePhase = pos - totalIn
        prevSample = mono[frameCount - 1]
        if !resampled.isEmpty {
            onSamples(resampled)
        }
    }
}

// MARK: - AVAssetWriter Recording Core (Zero-Rebased PTS, Wall-Clock Audio Pump)

private final class RecorderCore {
    private let writerQueue = DispatchQueue(label: "com.droidcast.recorder.writer", qos: .userInitiated)
    private let hostClock = CMClockGetHostTimeClock()

    private let downlinkRing = FloatRingBuffer(capacity: 24_000)
    private let micRing = FloatRingBuffer(capacity: 24_000)

    private var stateLock = os_unfair_lock()
    private var includeMicFlag = true
    private var isRecordingAudioFast = false
    private var isRecordingVideoFast = false

    private var activeMode: RecordingMode?
    private var outputURL: URL?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var audioFormatDesc: CMAudioFormatDescription?
    private var activeDimensions: CMVideoDimensions?

    private var sessionStarted = false
    private var sessionStartWall: CFAbsoluteTime = 0
    private var firstVideoHostPTS: CMTime?
    private var hasWrittenFirstVideoFrame = false
    private var lastVideoPTS: CMTime = .zero
    private var totalAudioSamplesWritten: Int64 = 0
    private var skipPFramesUntilNextKeyframe = false
    private var isStopping = false

    private var fallbackKeyframeData: Data?
    private var fallbackKeyframeFormat: CMVideoFormatDescription?
    private var fallbackTimer: DispatchSourceTimer?
    private var audioTimer: DispatchSourceTimer?
    private var rotationRolloverTriggered = false

    var onRotationDetected: ((Data, CMVideoFormatDescription, Bool) -> Void)?

    init() {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &audioFormatDesc
        )
    }

    func setIncludeMicrophone(_ enabled: Bool) {
        os_unfair_lock_lock(&stateLock)
        includeMicFlag = enabled
        os_unfair_lock_unlock(&stateLock)
        if !enabled {
            micRing.clear()
        }
    }

    private func isMicIncluded() -> Bool {
        os_unfair_lock_lock(&stateLock)
        let val = includeMicFlag
        os_unfair_lock_unlock(&stateLock)
        return val
    }

    private func setFastFlags(audio: Bool, video: Bool) {
        os_unfair_lock_lock(&stateLock)
        isRecordingAudioFast = audio
        isRecordingVideoFast = video
        os_unfair_lock_unlock(&stateLock)
    }

    func pushDownlinkFloatSamples(_ samples: [Float]) {
        os_unfair_lock_lock(&stateLock)
        let active = isRecordingAudioFast
        os_unfair_lock_unlock(&stateLock)
        guard active else { return }
        downlinkRing.push(samples)
    }

    func pushMicFloatSamples(_ samples: [Float]) {
        os_unfair_lock_lock(&stateLock)
        let active = isRecordingAudioFast && includeMicFlag
        os_unfair_lock_unlock(&stateLock)
        guard active else { return }
        micRing.push(samples)
    }

    func pushMicInt16Samples(_ samples: [Int16]) {
        os_unfair_lock_lock(&stateLock)
        let active = isRecordingAudioFast && includeMicFlag
        os_unfair_lock_unlock(&stateLock)
        guard active else { return }
        micRing.pushInt16(samples)
    }

    func start(
        mode: RecordingMode,
        outputURL: URL,
        initialFormat: CMVideoFormatDescription?,
        fallbackKeyframe: Data?,
        completion: @escaping (Bool) -> Void
    ) {
        writerQueue.async { [weak self] in
            guard let self else {
                completion(false)
                return
            }
            self.cleanupLocked()
            self.downlinkRing.clear()
            self.micRing.clear()

            self.activeMode = mode
            self.outputURL = outputURL
            self.isStopping = false
            self.sessionStarted = false
            self.sessionStartWall = 0
            self.firstVideoHostPTS = nil
            self.hasWrittenFirstVideoFrame = false
            self.lastVideoPTS = .zero
            self.totalAudioSamplesWritten = 0
            self.skipPFramesUntilNextKeyframe = false
            self.fallbackKeyframeData = fallbackKeyframe
            self.fallbackKeyframeFormat = initialFormat

            if mode == .audio {
                let ok = self.setupWriterLocked(mode: .audio, outputURL: outputURL, videoFormat: nil)
                if ok, let writer = self.writer {
                    writer.startSession(atSourceTime: .zero)
                    self.sessionStarted = true
                    self.sessionStartWall = CFAbsoluteTimeGetCurrent()
                    self.setFastFlags(audio: true, video: false)
                    self.startAudioMixerTimerLocked()
                }
                completion(ok)
            } else {
                if let fmt = initialFormat {
                    let ok = self.setupWriterLocked(mode: .screen, outputURL: outputURL, videoFormat: fmt)
                    if !ok {
                        self.cleanupLocked()
                        completion(false)
                        return
                    }
                }
                self.setFastFlags(audio: true, video: true)
                self.startFallbackKeyframeTimerLocked()
                completion(true)
            }
        }
    }

    func pushVideoSample(data: Data, formatDescription: CMVideoFormatDescription, isKeyFrame: Bool, pts: CMTime) {
        os_unfair_lock_lock(&stateLock)
        let active = isRecordingVideoFast
        os_unfair_lock_unlock(&stateLock)
        guard active else { return }

        writerQueue.async { [weak self] in
            guard let self, self.activeMode == .screen, !self.isStopping else { return }

            if self.writer == nil, let url = self.outputURL {
                guard self.setupWriterLocked(mode: .screen, outputURL: url, videoFormat: formatDescription) else {
                    return
                }
            }
            guard let writer = self.writer, let videoInput = self.videoInput else { return }

            let writePTS: CMTime
            if !self.sessionStarted {
                guard isKeyFrame else { return }
                writer.startSession(atSourceTime: .zero)
                self.sessionStarted = true
                self.sessionStartWall = CFAbsoluteTimeGetCurrent()
                self.firstVideoHostPTS = pts
                self.hasWrittenFirstVideoFrame = false
                self.lastVideoPTS = .zero
                self.fallbackTimer?.cancel()
                self.fallbackTimer = nil
                self.startAudioMixerTimerLocked()
                writePTS = .zero
            } else {
                if self.skipPFramesUntilNextKeyframe {
                    if !isKeyFrame {
                        return
                    }
                    self.skipPFramesUntilNextKeyframe = false
                }
                if let anchor = self.firstVideoHostPTS {
                    let elapsedSec = max(0.0, CMTimeGetSeconds(CMTimeSubtract(pts, anchor)))
                    let rel = CMTime(seconds: elapsedSec, preferredTimescale: 600_000)
                    if self.hasWrittenFirstVideoFrame && CMTimeCompare(rel, self.lastVideoPTS) <= 0 {
                        writePTS = CMTimeAdd(self.lastVideoPTS, CMTime(value: 600, timescale: 600_000)) // +1ms
                    } else {
                        writePTS = rel
                    }
                } else {
                    let elapsedSec = max(0.0, CFAbsoluteTimeGetCurrent() - self.sessionStartWall)
                    writePTS = CMTime(seconds: elapsedSec, preferredTimescale: 600_000)
                }
            }

            if let dims = self.activeDimensions {
                let newDims = CMVideoFormatDescriptionGetDimensions(formatDescription)
                if newDims.width != dims.width || newDims.height != dims.height {
                    if !self.rotationRolloverTriggered {
                        self.rotationRolloverTriggered = true
                        let cb = self.onRotationDetected
                        DispatchQueue.main.async {
                            cb?(data, formatDescription, isKeyFrame)
                        }
                    }
                    return
                }
            }

            guard videoInput.isReadyForMoreMediaData else { return }
            if let sbuf = self.makeVideoSampleBuffer(
                data: data,
                formatDescription: formatDescription,
                isKeyFrame: isKeyFrame,
                pts: writePTS
            ) {
                if videoInput.append(sbuf) {
                    self.hasWrittenFirstVideoFrame = true
                    self.lastVideoPTS = writePTS
                }
            }
        }
    }

    func stop(completion: @escaping (Result<(URL, RecordingMode), Error>) -> Void) {
        setFastFlags(audio: false, video: false)
        writerQueue.async { [weak self] in
            guard let self else {
                completion(.failure(NSError(domain: "SessionRecorder", code: -1)))
                return
            }
            guard let mode = self.activeMode, let url = self.outputURL else {
                completion(.failure(NSError(domain: "SessionRecorder", code: -2)))
                return
            }

            self.isStopping = true
            self.fallbackTimer?.cancel()
            self.fallbackTimer = nil
            self.audioTimer?.cancel()
            self.audioTimer = nil

            guard let writer = self.writer, self.sessionStarted else {
                try? FileManager.default.removeItem(at: url)
                self.cleanupLocked()
                completion(.failure(NSError(domain: "SessionRecorder", code: -3, userInfo: [NSLocalizedDescriptionKey: "未收到有效音视频数据"])))
                return
            }

            // Flush remaining audio up to current wall time before finalizing
            self.pumpAudioUpToWallClockLocked(maxChunks: 20)

            let audioEndPTS = CMTime(value: self.totalAudioSamplesWritten, timescale: 48_000)
            let endPTS = (mode == .screen) ? CMTimeMaximum(self.lastVideoPTS, audioEndPTS) : audioEndPTS
            writer.endSession(atSourceTime: endPTS)

            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()

            writer.finishWriting { [weak self] in
                let err = writer.error
                let status = writer.status
                self?.writerQueue.async {
                    self?.cleanupLocked()
                    if status == .completed {
                        completion(.success((url, mode)))
                    } else {
                        try? FileManager.default.removeItem(at: url)
                        completion(.failure(err ?? NSError(domain: "SessionRecorder", code: -4)))
                    }
                }
            }
        }
    }

    private func setupWriterLocked(mode: RecordingMode, outputURL: URL, videoFormat: CMVideoFormatDescription?) -> Bool {
        try? FileManager.default.removeItem(at: outputURL)
        let fileType: AVFileType = (mode == .screen) ? .mp4 : .m4a
        guard let newWriter = try? AVAssetWriter(outputURL: outputURL, fileType: fileType) else {
            return false
        }
        newWriter.shouldOptimizeForNetworkUse = true

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 128_000
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true
        guard newWriter.canAdd(aInput) else { return false }
        newWriter.add(aInput)

        var vInput: AVAssetWriterInput?
        if mode == .screen {
            guard let videoFormat else { return false }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
            input.expectsMediaDataInRealTime = true
            guard newWriter.canAdd(input) else { return false }
            newWriter.add(input)
            vInput = input
            activeDimensions = CMVideoFormatDescriptionGetDimensions(videoFormat)
        }

        guard newWriter.startWriting() else {
            return false
        }

        self.writer = newWriter
        self.audioInput = aInput
        self.videoInput = vInput
        return true
    }

    private func startFallbackKeyframeTimerLocked() {
        fallbackTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: writerQueue)
        timer.schedule(deadline: .now() + 0.35)
        timer.setEventHandler { [weak self] in
            guard let self,
                  self.activeMode == .screen,
                  !self.isStopping,
                  !self.sessionStarted,
                  let keyData = self.fallbackKeyframeData,
                  let fmt = self.fallbackKeyframeFormat,
                  let writer = self.writer,
                  let videoInput = self.videoInput else { return }

            let nowPTS = CMClockGetTime(self.hostClock)
            writer.startSession(atSourceTime: .zero)
            self.sessionStarted = true
            self.sessionStartWall = CFAbsoluteTimeGetCurrent()
            self.firstVideoHostPTS = nowPTS
            self.hasWrittenFirstVideoFrame = false
            self.lastVideoPTS = .zero
            self.skipPFramesUntilNextKeyframe = true
            if videoInput.isReadyForMoreMediaData,
               let sbuf = self.makeVideoSampleBuffer(
                   data: keyData,
                   formatDescription: fmt,
                   isKeyFrame: true,
                   pts: .zero
               ) {
                if videoInput.append(sbuf) {
                    self.hasWrittenFirstVideoFrame = true
                }
            }
            self.startAudioMixerTimerLocked()
        }
        timer.resume()
        fallbackTimer = timer
    }

    private func startAudioMixerTimerLocked() {
        audioTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: writerQueue)
        timer.schedule(deadline: .now() + 0.02, repeating: 0.02)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isStopping else { return }
            self.pumpAudioUpToWallClockLocked(maxChunks: 6)
        }
        timer.resume()
        audioTimer = timer
    }

    private func pumpAudioUpToWallClockLocked(maxChunks: Int) {
        guard sessionStarted,
              let audioInput,
              let audioFormatDesc else { return }

        let elapsed = max(0.0, CFAbsoluteTimeGetCurrent() - sessionStartWall)
        let targetSamples = Int64(elapsed * 48_000.0)
        let chunkSamples = 960 // 20ms @ 48kHz
        var chunksPumped = 0

        while chunksPumped < maxChunks,
              totalAudioSamplesWritten + Int64(chunkSamples) <= targetSamples,
              audioInput.isReadyForMoreMediaData {
            var dlBuf = [Float](repeating: 0, count: chunkSamples)
            var micBuf = [Float](repeating: 0, count: chunkSamples)

            dlBuf.withUnsafeMutableBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    downlinkRing.pop(count: chunkSamples, into: base)
                }
            }
            let mixMic = isMicIncluded()
            if mixMic {
                micBuf.withUnsafeMutableBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        micRing.pop(count: chunkSamples, into: base)
                    }
                }
            }

            let byteCount = chunkSamples * 2
            var pcmData = Data(count: byteCount)
            pcmData.withUnsafeMutableBytes { raw in
                let out = raw.bindMemory(to: Int16.self)
                for i in 0..<chunkSamples {
                    let sum = dlBuf[i] + (mixMic ? micBuf[i] : 0)
                    let clamped = max(-1.0, min(1.0, sum))
                    out[i] = Int16(clamped * 32767.0)
                }
            }

            let pts = CMTime(value: totalAudioSamplesWritten, timescale: 48_000)
            guard let sbuf = makeAudioSampleBuffer(
                pcmData: pcmData,
                formatDescription: audioFormatDesc,
                sampleCount: chunkSamples,
                pts: pts
            ) else {
                break
            }
            if audioInput.append(sbuf) {
                totalAudioSamplesWritten += Int64(chunkSamples)
                chunksPumped += 1
            } else {
                break
            }
        }
    }

    private func makeVideoSampleBuffer(
        data: Data,
        formatDescription: CMVideoFormatDescription,
        isKeyFrame: Bool,
        pts: CMTime
    ) -> CMSampleBuffer? {
        let length = data.count
        guard length > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        let status = data.withUnsafeBytes { rawPtr -> OSStatus in
            guard let base = rawPtr.baseAddress else { return -1 }
            var buf: CMBlockBuffer?
            let err = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: length,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: length,
                flags: 0,
                blockBufferOut: &buf
            )
            guard err == kCMBlockBufferNoErr, let created = buf else { return err }
            let copyErr = CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: created,
                offsetIntoDestination: 0,
                dataLength: length
            )
            blockBuffer = created
            return copyErr
        }
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = length
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        let sbErr = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbErr == noErr, let sampleBuffer else { return nil }

        if !isKeyFrame,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sampleBuffer
    }

    private func makeAudioSampleBuffer(
        pcmData: Data,
        formatDescription: CMAudioFormatDescription,
        sampleCount: Int,
        pts: CMTime
    ) -> CMSampleBuffer? {
        let length = pcmData.count
        var blockBuffer: CMBlockBuffer?
        let status = pcmData.withUnsafeBytes { rawPtr -> OSStatus in
            guard let base = rawPtr.baseAddress else { return -1 }
            var buf: CMBlockBuffer?
            let err = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: length,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: length,
                flags: 0,
                blockBufferOut: &buf
            )
            guard err == kCMBlockBufferNoErr, let created = buf else { return err }
            let copyErr = CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: created,
                offsetIntoDestination: 0,
                dataLength: length
            )
            blockBuffer = created
            return copyErr
        }
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        var sampleBuffer: CMSampleBuffer?
        let sbErr = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: sampleCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard sbErr == noErr else { return nil }
        return sampleBuffer
    }

    private func cleanupLocked() {
        setFastFlags(audio: false, video: false)
        fallbackTimer?.cancel()
        fallbackTimer = nil
        audioTimer?.cancel()
        audioTimer = nil
        writer = nil
        videoInput = nil
        audioInput = nil
        activeDimensions = nil
        activeMode = nil
        outputURL = nil
        fallbackKeyframeData = nil
        fallbackKeyframeFormat = nil
        sessionStarted = false
        sessionStartWall = 0
        firstVideoHostPTS = nil
        hasWrittenFirstVideoFrame = false
        skipPFramesUntilNextKeyframe = false
        rotationRolloverTriggered = false
        isStopping = false
    }
}

// MARK: - MainActor SessionRecorder

@MainActor
final class SessionRecorder: ObservableObject {
    @Published private(set) var activeMode: RecordingMode? = nil
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published var includeMicrophone: Bool = true {
        didSet {
            core.setIncludeMicrophone(includeMicrophone)
            syncFallbackMicState()
        }
    }
    @Published private(set) var statusToast: String? = nil
    @Published private(set) var lastSavedItem: RecordingItem? = nil

    var onAudioSessionChanged: (() -> Void)?

    private let core = RecorderCore()
    private let fallbackMic = FallbackMicCapture()
    private var voiceBridgeActive = false
    private var isStopping = false
    private var startDate: Date?
    private var uiTimer: Timer?
    private var toastTask: Task<Void, Never>?

    init() {
        core.onRotationDetected = { [weak self] data, newFormat, isKeyFrame in
            Task { @MainActor [weak self] in
                self?.handleRotationRollover(data: data, newFormat: newFormat, isKeyFrame: isKeyFrame)
            }
        }
    }

    private func handleRotationRollover(data: Data, newFormat: CMVideoFormatDescription, isKeyFrame: Bool) {
        guard activeMode == .screen, !isStopping else { return }
        stopRecording(customToast: "屏幕已旋转，已自动分段继续录屏") { [weak self] in
            guard let self else { return }
            self.startScreenRecording(
                initialFormat: newFormat,
                fallbackKeyframe: isKeyFrame ? data : nil
            )
        }
    }

    func setVoiceBridgeActive(_ active: Bool) {
        voiceBridgeActive = active
        syncFallbackMicState()
    }

    func pushVideoSample(data: Data, formatDescription: CMVideoFormatDescription, isKeyFrame: Bool, pts: CMTime) {
        core.pushVideoSample(data: data, formatDescription: formatDescription, isKeyFrame: isKeyFrame, pts: pts)
    }

    func pushDownlinkFloatSamples(_ samples: [Float]) {
        core.pushDownlinkFloatSamples(samples)
    }

    func pushMicInt16Samples(_ samples: [Int16]) {
        core.pushMicInt16Samples(samples)
    }

    func startScreenRecording(initialFormat: CMVideoFormatDescription?, fallbackKeyframe: Data?) {
        guard initialFormat != nil else {
            showToast("画面加载中，请稍后再试")
            return
        }
        startRecording(mode: .screen, initialFormat: initialFormat, fallbackKeyframe: fallbackKeyframe)
    }

    func startAudioRecording() {
        startRecording(mode: .audio, initialFormat: nil, fallbackKeyframe: nil)
    }

    func stopRecording(customToast: String? = nil, completion: (() -> Void)? = nil) {
        guard activeMode != nil, !isStopping else {
            completion?()
            return
        }
        isStopping = true
        uiTimer?.invalidate()
        uiTimer = nil
        fallbackMic.stop()
        activeMode = nil
        elapsedSeconds = 0
        startDate = nil

        core.stop { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else {
                    completion?()
                    return
                }
                self.isStopping = false
                switch result {
                case .success(let (url, mode)):
                    let loaded = await RecordingsStore.shared.reloadAsync()
                    self.lastSavedItem = loaded.first { $0.url == url }
                    if let customToast {
                        if mode == .screen {
                            _ = await RecordingsStore.shared.saveVideoToPhotos(url: url)
                        }
                        self.showToast(customToast)
                    } else if mode == .screen {
                        let savedToPhotos = await RecordingsStore.shared.saveVideoToPhotos(url: url)
                        self.showToast(savedToPhotos ? "录屏已保存到相册与录制记录" : "录屏已保存到录制记录")
                    } else {
                        self.showToast("录音已保存到录制记录")
                    }
                case .failure(let err):
                    self.showToast("录制失败：\(err.localizedDescription)")
                }
                self.onAudioSessionChanged?()
                completion?()
            }
        }
    }

    private func startRecording(
        mode: RecordingMode,
        initialFormat: CMVideoFormatDescription?,
        fallbackKeyframe: Data?
    ) {
        guard activeMode == nil, !isStopping else { return }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let ts = formatter.string(from: Date())
        let filename = mode == .screen ? "Screen_\(ts).mp4" : "Audio_\(ts).m4a"
        let url = RecordingsStore.shared.recordingsDirectory.appendingPathComponent(filename)

        core.setIncludeMicrophone(includeMicrophone)
        core.start(mode: mode, outputURL: url, initialFormat: initialFormat, fallbackKeyframe: fallbackKeyframe) { [weak self] ok in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard ok else {
                    self.showToast("无法启动录制")
                    return
                }
                self.activeMode = mode
                self.startDate = Date()
                self.elapsedSeconds = 0
                self.startUITimer()
                self.syncFallbackMicState()
            }
        }
    }

    private func syncFallbackMicState() {
        if activeMode != nil && includeMicrophone && !voiceBridgeActive {
            fallbackMic.start(
                onSamples: { [weak core] samples in
                    core?.pushMicFloatSamples(samples)
                },
                onSessionChanged: { [weak self] in
                    self?.onAudioSessionChanged?()
                }
            )
        } else {
            fallbackMic.stop()
        }
    }

    private func startUITimer() {
        uiTimer?.invalidate()
        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.startDate else { return }
                self.elapsedSeconds = Date().timeIntervalSince(start)
            }
        }
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        statusToast = text
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            self?.statusToast = nil
        }
    }
}
