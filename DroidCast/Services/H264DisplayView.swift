import SwiftUI
import AVFoundation
import CoreMedia
import DroidCastCore

final class H264PlayerUIView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    var videoSize: CGSize = CGSize(width: 1080, height: 2400)
    var onTouch: ((AndroidMotionAction, Int32, Int32) -> Void)?
    var onVideoSizeChanged: ((CGSize) -> Void)?

    private let decodeQueue = DispatchQueue(label: "com.droidcast.h264.decode", qos: .userInteractive)
    private var formatDescription: CMVideoFormatDescription?
    private var lastSPS: Data?
    private var lastPPS: Data?
    private var needsKeyframe = false
    private var displayLink: CADisplayLink?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = false
        displayLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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

    func enqueue(_ frame: ScrcpyVideoFrame) {
        decodeQueue.async { [weak self] in
            self?.processFrame(frame)
        }
    }

    func recoverAfterForeground() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.displayLayer.flush()
            if let sps = self.lastSPS, let pps = self.lastPPS {
                self.updateFormatDescription(sps: sps, pps: pps)
            }
            self.needsKeyframe = true
        }
    }

    func flush() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.displayLayer.flushAndRemoveImage()
            self.formatDescription = nil
            self.lastSPS = nil
            self.lastPPS = nil
            self.needsKeyframe = false
        }
    }

    private func processFrame(_ frame: ScrcpyVideoFrame) {
        if frame.isConfig {
            let (sps, pps) = H264AnnexBParser.extractSPSPPS(from: frame.annexBData)
            if let sps, let pps {
                lastSPS = sps
                lastPPS = pps
                updateFormatDescription(sps: sps, pps: pps)
            }
            return
        }

        if frame.isKeyFrame {
            let (sps, pps) = H264AnnexBParser.extractSPSPPS(from: frame.annexBData)
            if let sps, let pps {
                lastSPS = sps
                lastPPS = pps
                updateFormatDescription(sps: sps, pps: pps)
            }
            needsKeyframe = false
        } else if needsKeyframe {
            // Wait for next IDR frame after foreground recovery or decoder flush
            return
        }

        guard let formatDescription else { return }

        let avcc = H264AnnexBParser.convertToAVCC(frame.annexBData)
        guard !avcc.isEmpty else { return }

        var blockBuffer: CMBlockBuffer?
        let length = avcc.count
        let status = avcc.withUnsafeBytes { rawPtr -> OSStatus in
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
            presentationTimeStamp: .zero,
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
            if let sps = lastSPS, let pps = lastPPS {
                updateFormatDescription(sps: sps, pps: pps)
            }
            if !frame.isKeyFrame {
                needsKeyframe = true
                return
            }
        }
        displayLayer.enqueue(sampleBuffer)
    }

    private func updateFormatDescription(sps: Data, pps: Data) {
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
        if status == noErr, let newDesc {
            self.formatDescription = newDesc
            let dims = CMVideoFormatDescriptionGetDimensions(newDesc)
            if dims.width > 0 && dims.height > 0 {
                let newSize = CGSize(width: Int(dims.width), height: Int(dims.height))
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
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

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, let (x, y) = mapPoint(touch.location(in: self)) else { return }
        onTouch?(.down, x, y)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, let (x, y) = mapPoint(touch.location(in: self)) else { return }
        onTouch?(.move, x, y)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, let (x, y) = mapPoint(touch.location(in: self)) else { return }
        onTouch?(.up, x, y)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, let (x, y) = mapPoint(touch.location(in: self)) else { return }
        onTouch?(.up, x, y)
    }
}

struct H264DisplayView: UIViewRepresentable {
    let playerView: H264PlayerUIView
    let videoSize: CGSize
    let onTouch: (AndroidMotionAction, Int32, Int32) -> Void

    func makeUIView(context: Context) -> H264PlayerUIView {
        playerView.onTouch = onTouch
        return playerView
    }

    func updateUIView(_ uiView: H264PlayerUIView, context: Context) {
        uiView.videoSize = videoSize
        uiView.onTouch = onTouch
    }
}
