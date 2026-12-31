import AVFoundation
import BubbleKit
import UIKit
import VideoToolbox

/// Sends the camera as an upright 1280 x 720 picture, however the phone is held.
final class PhoneCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "bubble.camera", qos: .userInitiated)
    private let encoder: VideoEncoder
    private let output = AVCaptureVideoDataOutput()
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var watching: NSKeyValueObservation?
    private var position = AVCaptureDevice.Position.front
    #if targetEnvironment(simulator)
    private var timer: DispatchSourceTimer?
    #endif

    init?(send: @escaping @Sendable (Data, Bool, UInt32) -> Void) {
        let r = StreamRequest(width: 1280, height: 720, scale: 1, frameRate: 30, bitrate: 5_000_000, codec: .h264)
        guard let e = VideoEncoder(width: 1280, height: 720, request: r, output: send) else { return nil }
        encoder = e
        super.init()
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        // Fills the wide picture from a tall one by cutting off top and bottom.
        if let transfer { VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Trim) }
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferWidthKey: 1280,
            kCVPixelBufferHeightKey: 720, kCVPixelBufferIOSurfacePropertiesKey: [:],
        ] as CFDictionary, &pool)
        queue.async { self.begin() }
    }

    func requestKeyframe() { encoder.requestKeyframe() }

    func flip() {
        queue.async { [self] in
            position = position == .front ? .back : .front
            use(position)
        }
    }

    func stop() {
        queue.async { [self] in
            #if targetEnvironment(simulator)
            timer?.cancel()
            #endif
            watching = nil
            session.stopRunning()
        }
    }

    private func begin() {
        #if targetEnvironment(simulator)
        // No camera here, so a slowly changing colour stands in.
        let t = DispatchSource.makeTimerSource(queue: queue)
        var n = 0
        t.schedule(deadline: .now(), repeating: 1 / 30)
        t.setEventHandler { [weak self] in
            guard let self, let pool else { return }
            var made: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
            guard let made else { return }
            CVPixelBufferLockBaseAddress(made, [])
            n += 1
            for plane in 0..<2 {
                memset(CVPixelBufferGetBaseAddressOfPlane(made, plane), Int32(plane == 0 ? 60 + n % 120 : 90 + n % 60),
                       CVPixelBufferGetBytesPerRowOfPlane(made, plane) * CVPixelBufferGetHeightOfPlane(made, plane))
            }
            CVPixelBufferUnlockBaseAddress(made, [])
            encoder.encode(made, at: CMClock.hostTimeClock.time)
        }
        t.resume()
        timer = t
        #else
        session.beginConfiguration()
        session.sessionPreset = .hd1920x1080
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()
        use(position)
        session.startRunning()
        #endif
    }

    private func use(_ p: AVCaptureDevice.Position) {
        guard let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: p) ?? .default(for: .video),
              let input = try? AVCaptureDeviceInput(device: d) else { return }
        session.beginConfiguration()
        session.inputs.forEach(session.removeInput)
        if session.canAddInput(input) { session.addInput(input) }
        session.commitConfiguration()
        if (try? d.lockForConfiguration()) != nil {
            let thirty = CMTime(value: 1, timescale: 30)
            if d.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }) {
                d.activeVideoMinFrameDuration = thirty; d.activeVideoMaxFrameDuration = thirty
            }
            d.unlockForConfiguration()
        }
        let r = AVCaptureDevice.RotationCoordinator(device: d, previewLayer: nil)
        rotation = r
        watching = r.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] r, _ in
            let angle = r.videoRotationAngleForHorizonLevelCapture
            self?.queue.async { [weak self] in
                guard let c = self?.output.connection(with: .video), c.isVideoRotationAngleSupported(angle) else { return }
                c.videoRotationAngle = angle
            }
        }
        encoder.requestKeyframe()
    }

    func captureOutput(_ o: AVCaptureOutput, didOutput b: CMSampleBuffer, from c: AVCaptureConnection) {
        guard let image = b.imageBuffer, let transfer, let pool else { return }
        var made: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let made,
              VTPixelTransferSessionTransferImage(transfer, from: image, to: made) == noErr else { return }
        encoder.encode(made, at: b.presentationTimeStamp)
    }
}

/// What the camera sees, mirrored as people expect of themselves.
import SwiftUI
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        private var turning: AVCaptureDevice.RotationCoordinator?
        private var watching: NSKeyValueObservation?
        private weak var device: AVCaptureDevice?
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        override func layoutSubviews() {
            super.layoutSubviews()
            follow()
        }
        func follow() {
            guard let d = (preview.session?.inputs.first as? AVCaptureDeviceInput)?.device, d !== device else { return }
            device = d
            let r = AVCaptureDevice.RotationCoordinator(device: d, previewLayer: preview)
            turning = r
            watching = r.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] r, _ in
                let angle = r.videoRotationAngleForHorizonLevelPreview
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    if let c = self?.preview.connection, c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
                } }
            }
        }
    }
    func makeUIView(context: Context) -> Preview {
        let v = Preview()
        v.preview.session = session
        v.preview.videoGravity = .resizeAspectFill
        v.backgroundColor = .darkGray
        v.isUserInteractionEnabled = false
        return v
    }
    func updateUIView(_ v: Preview, context: Context) {
        // The camera starts on another queue, and may have been flipped.
        for t in [0.3, 1, 2] { DispatchQueue.main.asyncAfter(deadline: .now() + t) { v.follow() } }
    }
}
