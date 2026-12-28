import SwiftUI
import AVFoundation
import CoreMedia
import DroidCastCore

final class H264PlayerUIView: UIView, @unchecked Sendable {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    var videoSize: CGSize = CGSize(width: 1080, height: 2400)
    var videoCodec: ScrcpyVideoCodec = .h264
    var onTouch: ((AndroidMotionAction, UInt64, Int32, Int32) -> Void)?
    var onVideoSizeChanged: ((CGSize) -> Void)?
    var onFPSUpdated: ((Int) -> Void)?
    var onVideoSampleForRecording: ((Data, CMVideoFormatDescription, Bool, CMTime) -> Void)?

    private let decodeQueue = DispatchQueue(label: "com.droidcast.h264.decode", qos: .userInteractive)
    private let hostClock = CMClockGetHostTimeClock()
    private var formatDescription: CMVideoFormatDescription?
    private var lastVPS: Data?
    private var lastSPS: Data?
    private var lastPPS: Data?
    private var lastKeyFrameData: Data?
    private var lastKeyFrameFormat: CMVideoFormatDescription?
    private var needsKeyframe = false
    private var displayLink: CADisplayLink?
    private var activePointers: [ObjectIdentifier: UInt64] = [:]
    private var nextPointerId: UInt64 = 1

    private var frameCountWindow = 0
    private var lastFPSReportTime = CFAbsoluteTimeGetCurrent()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        displayLayer.videoGravity = .resizeAspect
        configureTimebase()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureTimebase() {
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: hostClock,
            timebaseOut: &timebase
        ) == noErr, let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(hostClock))
            CMTimebaseSetRate(timebase, rate: 1.0)
            displayLayer.controlTimebase = timebase
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            startProMotionHint()
        } else {
            stopProMotionHint()
        }
    }

    private func startProMotionHint() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(onDisplayLinkTick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopProMotionHint() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func onDisplayLinkTick() {}

    func setCodec(_ codec: ScrcpyVideoCodec) {
        decodeQueue.async { [weak self] in
            self?.videoCodec = codec
        }
    }

    func enqueue(_ frame: ScrcpyVideoFrame) {
        decodeQueue.async { [weak self] in
            self?.processFrame(frame)
        }
    }

    func recoverAfterForeground() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.displayLayer.flush()
            self.configureTimebase()
            self.rebuildFormatDescriptionFromCache()
            self.needsKeyframe = true
        }
    }

    func flush() {
        activePointers.removeAll()
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.displayLayer.flushAndRemoveImage()
            self.formatDescription = nil
            self.lastVPS = nil
            self.lastSPS = nil
            self.lastPPS = nil
            self.lastKeyFrameData = nil
            self.lastKeyFrameFormat = nil
            self.needsKeyframe = false
            self.frameCountWindow = 0
        }
    }

    func fetchLatestKeyframe(_ completion: @escaping (Data?, CMVideoFormatDescription?) -> Void) {
        decodeQueue.async { [weak self] in
            completion(self?.lastKeyFrameData, self?.lastKeyFrameFormat ?? self?.formatDescription)
        }
    }

    private func processFrame(_ frame: ScrcpyVideoFrame) {
        let sampleData: Data
        switch videoCodec {
        case .h264:
            let parsed = H264AnnexBParser.parseH264Frame(frame.annexBData)
            if let sps = parsed.sps, let pps = parsed.pps {
                lastSPS = sps
                lastPPS = pps
                updateH264FormatDescription(sps: sps, pps: pps)
            }
            if frame.isConfig { return }
            sampleData = parsed.avcc

        case .h265:
            let parsed = H264AnnexBParser.parseHEVCFrame(frame.annexBData)
            if let vps = parsed.vps, let sps = parsed.sps, let pps = parsed.pps {
                lastVPS = vps
                lastSPS = sps
                lastPPS = pps
                updateHEVCFormatDescription(vps: vps, sps: sps, pps: pps)
            }
            if frame.isConfig { return }
            sampleData = parsed.hvcc
        }

        if frame.isKeyFrame {
            needsKeyframe = false
        } else if needsKeyframe {
            return
        }

        guard let formatDescription, !sampleData.isEmpty else { return }

        let nowPTS = CMClockGetTime(hostClock)
        if frame.isKeyFrame {
            lastKeyFrameData = sampleData
            lastKeyFrameFormat = formatDescription
        }
        onVideoSampleForRecording?(sampleData, formatDescription, frame.isKeyFrame, nowPTS)

        var blockBuffer: CMBlockBuffer?
        let length = sampleData.count
        let status = sampleData.withUnsafeBytes { rawPtr -> OSStatus in
            guard let base = rawPtr.baseAddress else { return -1 }
            var buf: CMBlockBuffer?
            let createErr = CMBlockBufferCreateWithMemoryBlock(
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
            guard createErr == kCMBlockBufferNoErr, let created = buf else {
                return createErr
            }
            let replaceErr = CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: created,
                offsetIntoDestination: 0,
                dataLength: length
            )
            blockBuffer = created
            return replaceErr
        }

        guard status == kCMBlockBufferNoErr, let blockBuffer else { return }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = length
        var timingInfo = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: nowPTS,
            decodeTimeStamp: .invalid
        )

        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timingInfo,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )

        guard sbStatus == noErr, let sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        if displayLayer.status == .failed {
            displayLayer.flush()
            configureTimebase()
            rebuildFormatDescriptionFromCache()
            if !frame.isKeyFrame {
                needsKeyframe = true
                return
            }
        }

        displayLayer.enqueue(sampleBuffer)

        frameCountWindow += 1
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastFPSReportTime
        if elapsed >= 1.0 {
            let fps = Int((Double(frameCountWindow) / elapsed).rounded())
            frameCountWindow = 0
            lastFPSReportTime = now
            DispatchQueue.main.async { [weak self] in
                self?.onFPSUpdated?(fps)
            }
        }
    }

    private func rebuildFormatDescriptionFromCache() {
        switch videoCodec {
        case .h264:
            if let sps = lastSPS, let pps = lastPPS {
                updateH264FormatDescription(sps: sps, pps: pps)
            }
        case .h265:
            if let vps = lastVPS, let sps = lastSPS, let pps = lastPPS {
                updateHEVCFormatDescription(vps: vps, sps: sps, pps: pps)
            }
        }
    }

    private func updateH264FormatDescription(sps: Data, pps: Data) {
        var newDesc: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw -> OSStatus in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return -1
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newDesc
                )
            }
        }
        applyNewFormatDescription(status: status, newDesc: newDesc)
    }

    private func updateHEVCFormatDescription(vps: Data, sps: Data, pps: Data) {
        var newDesc: CMVideoFormatDescription?
        let status = vps.withUnsafeBytes { vpsRaw in
            sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw -> OSStatus in
                    guard let vpsPtr = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return -1
                    }
                    let pointers: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: pointers,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &newDesc
                    )
                }
            }
        }
        applyNewFormatDescription(status: status, newDesc: newDesc)
    }

    private func applyNewFormatDescription(status: OSStatus, newDesc: CMVideoFormatDescription?) {
        guard status == noErr, let newDesc else { return }
        self.formatDescription = newDesc
        let dims = CMVideoFormatDescriptionGetDimensions(newDesc)
        if dims.width > 0 && dims.height > 0 {
            let newSize = CGSize(width: Int(dims.width), height: Int(dims.height))
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.videoSize != newSize {
                    self.videoSize = newSize
                    self.onVideoSizeChanged?(newSize)
                }
            }
        }
    }

    // MARK: - Touch Coordinate Mapping

    private func mapPoint(_ point: CGPoint) -> (Int32, Int32)? {
        guard videoSize.width > 0, videoSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return nil
        }
        let videoRect = AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
        guard videoRect.width > 0, videoRect.height > 0 else { return nil }

        let normX = max(0, min(1, (point.x - videoRect.minX) / videoRect.width))
        let normY = max(0, min(1, (point.y - videoRect.minY) / videoRect.height))
        let x = Int32((normX * videoSize.width).rounded())
        let y = Int32((normY * videoSize.height).rounded())
        return (
            max(0, min(Int32(videoSize.width) - 1, x)),
            max(0, min(Int32(videoSize.height) - 1, y))
        )
    }

    private func allocatePointerId(for touch: UITouch) -> UInt64 {
        let key = ObjectIdentifier(touch)
        if let existing = activePointers[key] {
            return existing
        }
        let pid = nextPointerId
        nextPointerId = (nextPointerId == UInt64.max - 10) ? 1 : (nextPointerId + 1)
        activePointers[key] = pid
        return pid
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let (x, y) = mapPoint(touch.location(in: self)) else { continue }
            let pid = allocatePointerId(for: touch)
            onTouch?(.down, pid, x, y)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let (x, y) = mapPoint(touch.location(in: self)) else { continue }
            let pid = allocatePointerId(for: touch)
            onTouch?(.move, pid, x, y)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let key = ObjectIdentifier(touch)
            let pid = activePointers.removeValue(forKey: key) ?? nextPointerId
            guard let (x, y) = mapPoint(touch.location(in: self)) else { continue }
            onTouch?(.up, pid, x, y)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let key = ObjectIdentifier(touch)
            let pid = activePointers.removeValue(forKey: key) ?? nextPointerId
            guard let (x, y) = mapPoint(touch.location(in: self)) else { continue }
            onTouch?(.up, pid, x, y)
        }
    }
}

struct H264DisplayView: UIViewRepresentable {
    let playerView: H264PlayerUIView
    let videoSize: CGSize
    let onTouch: (AndroidMotionAction, UInt64, Int32, Int32) -> Void

    func makeUIView(context: Context) -> H264PlayerUIView {
        playerView.onTouch = onTouch
        return playerView
    }

    func updateUIView(_ uiView: H264PlayerUIView, context: Context) {
        uiView.videoSize = videoSize
        uiView.onTouch = onTouch
    }
}
