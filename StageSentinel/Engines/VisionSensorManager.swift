// Copyright © 2026 anyplan. All Rights Reserved.
// StageSentinel — 공연장 현장 감시용 iPad 앱
//
// 카메라를 아주 낮은 해상도·낮은 프레임으로 돌려 무대 밝기와 구역 움직임을 잽니다.
// 미리보기 화면은 설정 모드에서만 붙이고, 감시 모드에서는 계층에서 완전히 뗍니다.

import AVFoundation
import Combine
import CoreMedia
import CoreVideo
import Foundation
import UIKit

/// 카메라 눈 역할. 평균 밝기와 감시 구역 변화량만 계산합니다.
final class VisionSensorManager: NSObject, ObservableObject {
    /// 설정 화면이 미리보기를 붙일 때 쓰는 세션입니다.
    let session = AVCaptureSession()

    @Published private(set) var isRunning = false
    @Published private(set) var permissionDenied = false
    @Published private(set) var statusText = "카메라 대기"
    @Published private(set) var lastLuma: Double = 0
    @Published private(set) var currentISO: Float = 0
    @Published private(set) var currentShutterSeconds: Double = 0
    @Published private(set) var measuredFPS: Int = 0
    @Published private(set) var exposureLocked = false

    /// 필터 엔진이 받아 가는 측정값입니다.
    var onMetrics: ((VisionMetrics) -> Void)?

    private let sessionQueue = DispatchQueue(label: "StageSentinel.vision.session")
    private let outputQueue = DispatchQueue(label: "StageSentinel.vision.output")
    private let videoOutput = AVCaptureVideoDataOutput()
    private var device: AVCaptureDevice?
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private weak var previewHost: UIView?

    private var settings = SensorSettings.default
    private var previousLuma: Double = 0
    private var previousROIGray: [[UInt8]] = []
    private var frameCountForFPS = 0
    private var fpsWindowStart = CACurrentMediaTime()
    private var lastProcessTime: TimeInterval = 0
    /// 초당 8장만 처리합니다. 5~10 FPS 범위의 가운데 값입니다.
    private let targetFPS: Double = 8
    private var analyzing = false

    // MARK: - 수명

    func apply(settings: SensorSettings) {
        outputQueue.async { [weak self] in
            self?.settings = settings.sanitized()
            if self?.settings.rois.count != self?.previousROIGray.count {
                self?.previousROIGray = []
            }
        }
        DispatchQueue.main.async { [weak self] in
            self?.exposureLocked = settings.exposureLocked
        }
    }

    /// 카메라 권한을 확인하고 세션을 준비합니다.
    func prepare() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            sessionQueue.async { [weak self] in
                self?.configureSessionIfNeeded()
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                if granted {
                    self?.sessionQueue.async {
                        self?.configureSessionIfNeeded()
                    }
                } else {
                    DispatchQueue.main.async {
                        self?.permissionDenied = true
                        self?.statusText = "카메라 권한이 없습니다"
                    }
                }
            }
        default:
            DispatchQueue.main.async { [weak self] in
                self?.permissionDenied = true
                self?.statusText = "설정에서 카메라 권한을 허용해 주세요"
            }
        }
    }

    func start() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureSessionIfNeeded()
            if !self.session.isRunning {
                self.session.startRunning()
            }
            let running = self.session.isRunning
            DispatchQueue.main.async {
                self.isRunning = running
                self.statusText = running ? "카메라 동작 중" : "카메라를 열 수 없습니다"
            }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            DispatchQueue.main.async {
                self.isRunning = false
                self.statusText = "카메라 정지"
            }
        }
    }

    /// 분석만 멈추고 세션은 유지합니다. 감시 일시정지 때 CPU를 줄입니다.
    func setAnalyzing(_ enabled: Bool) {
        outputQueue.async { [weak self] in
            self?.analyzing = enabled
        }
    }

    // MARK: - 미리보기

    /// 설정 화면 뷰에 미리보기 레이어를 붙입니다.
    func attachPreview(to view: UIView) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.detachPreview()
            let layer = AVCaptureVideoPreviewLayer(session: self.session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.insertSublayer(layer, at: 0)
            self.previewLayer = layer
            self.previewHost = view
        }
    }

    func layoutPreview() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let host = self.previewHost else { return }
            self.previewLayer?.frame = host.bounds
        }
    }

    /// 감시 모드로 갈 때 미리보기 레이어를 뷰 계층에서 완전히 제거합니다.
    func detachPreview() {
        let work = { [weak self] in
            guard let self else { return }
            self.previewLayer?.session = nil
            self.previewLayer?.removeFromSuperlayer()
            self.previewLayer = nil
            self.previewHost = nil
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    // MARK: - 노출 잠금

    /// 지금 보이는 밝기를 기준으로 ISO와 셔터 속도를 수동 고정합니다.
    func lockCurrentExposure() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.device else { return }
            do {
                try device.lockForConfiguration()
                if device.isExposureModeSupported(.custom) {
                    let duration = device.exposureDuration
                    let iso = device.iso
                    device.setExposureModeCustom(duration: duration, iso: iso, completionHandler: nil)
                } else if device.isExposureModeSupported(.locked) {
                    device.exposureMode = .locked
                }
                if device.isWhiteBalanceModeSupported(.locked) {
                    device.whiteBalanceMode = .locked
                }
                device.unlockForConfiguration()
                let iso = device.iso
                let seconds = CMTimeGetSeconds(device.exposureDuration)
                DispatchQueue.main.async {
                    self.exposureLocked = true
                    self.currentISO = iso
                    self.currentShutterSeconds = seconds
                    self.statusText = "노출을 고정했습니다"
                }
            } catch {
                DispatchQueue.main.async {
                    self.statusText = "노출을 고정하지 못했습니다"
                }
            }
        }
    }

    /// 다시 자동 노출로 되돌립니다. 설정 모드에서 기준 화면을 다시 잡을 때 씁니다.
    func unlockExposure() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.device else { return }
            do {
                try device.lockForConfiguration()
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.exposureLocked = false
                    self.statusText = "자동 노출로 되돌렸습니다"
                }
            } catch {
                DispatchQueue.main.async {
                    self.statusText = "자동 노출로 바꾸지 못했습니다"
                }
            }
        }
    }

    // MARK: - 세션 구성

    private func configureSessionIfNeeded() {
        if device != nil { return }

        session.beginConfiguration()
        session.sessionPreset = .inputPriority

        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video) else {
            session.commitConfiguration()
            DispatchQueue.main.async { [weak self] in
                self?.statusText = "이 기기에서는 카메라를 열 수 없습니다"
            }
            return
        }

        do {
            let input = try AVCaptureDeviceInput(device: camera)
            if session.canAddInput(input) {
                session.addInput(input)
            }
        } catch {
            session.commitConfiguration()
            DispatchQueue.main.async { [weak self] in
                self?.statusText = "카메라 입력을 연결하지 못했습니다"
            }
            return
        }

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        videoOutput.setSampleBufferDelegate(self, queue: outputQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
        }

        applyLowestFormatAndFrameRate(on: camera)
        disableAutoExposureAndWhiteBalance(on: camera)

        session.commitConfiguration()
        device = camera
        analyzing = true

        DispatchQueue.main.async { [weak self] in
            self?.statusText = "카메라 준비 완료"
        }
    }

    /// 352x288을 우선하고, 없으면 640x480, 그래도 없으면 가장 작은 포맷을 고릅니다.
    private func applyLowestFormatAndFrameRate(on camera: AVCaptureDevice) {
        let formats = camera.formats
        let chosen =
            formats.first(where: { matches($0, width: 352, height: 288) })
            ?? formats.first(where: { matches($0, width: 640, height: 480) })
            ?? formats.min(by: { pixelCount($0) < pixelCount($1) })

        do {
            try camera.lockForConfiguration()
            if let chosen {
                camera.activeFormat = chosen
            }
            let desired = targetFPS
            var applied = false
            for range in camera.activeFormat.videoSupportedFrameRateRanges {
                if range.minFrameRate <= desired && desired <= range.maxFrameRate {
                    let duration = CMTime(value: 1, timescale: CMTimeScale(desired))
                    camera.activeVideoMinFrameDuration = duration
                    camera.activeVideoMaxFrameDuration = duration
                    applied = true
                    break
                }
            }
            if !applied, let range = camera.activeFormat.videoSupportedFrameRateRanges.first {
                let fps = min(max(desired, range.minFrameRate), min(10, range.maxFrameRate))
                let clamped = max(5, fps)
                let duration = CMTime(value: 1, timescale: CMTimeScale(clamped.rounded()))
                camera.activeVideoMinFrameDuration = duration
                camera.activeVideoMaxFrameDuration = duration
            }
            camera.unlockForConfiguration()
        } catch {
            // 포맷을 못 바꿔도 기본 세션으로 감시는 계속합니다.
        }
    }

    /// 자동 노출과 자동 화이트밸런스를 끕니다. 이후 사용자가 수동 고정합니다.
    private func disableAutoExposureAndWhiteBalance(on camera: AVCaptureDevice) {
        do {
            try camera.lockForConfiguration()
            if camera.isExposureModeSupported(.locked) {
                camera.exposureMode = .locked
            } else if camera.isExposureModeSupported(.custom) {
                camera.setExposureModeCustom(
                    duration: camera.exposureDuration,
                    iso: camera.iso,
                    completionHandler: nil
                )
            }
            if camera.isWhiteBalanceModeSupported(.locked) {
                camera.whiteBalanceMode = .locked
            }
            camera.unlockForConfiguration()
        } catch {
            // 일부 시뮬레이터 카메라는 수동 고정을 지원하지 않습니다.
        }
    }

    private func matches(_ format: AVCaptureDevice.Format, width: Int32, height: Int32) -> Bool {
        let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return size.width == width && size.height == height
    }

    private func pixelCount(_ format: AVCaptureDevice.Format) -> Int32 {
        let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return size.width * size.height
    }

    // MARK: - 프레임 분석 (CPU를 아끼려고 성기게 읽습니다)

    private func handle(sampleBuffer: CMSampleBuffer) {
        guard analyzing else { return }

        let now = CACurrentMediaTime()
        let minInterval = 1.0 / targetFPS
        if now - lastProcessTime < minInterval * 0.85 {
            return
        }
        lastProcessTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let luma = averageLuma(pixelBuffer)
        let mads = roiMeanAbsDiffs(pixelBuffer)
        previousLuma = lastPublishedLuma(luma)

        frameCountForFPS += 1
        if now - fpsWindowStart >= 1.0 {
            let fps = frameCountForFPS
            frameCountForFPS = 0
            fpsWindowStart = now
            DispatchQueue.main.async { [weak self] in
                self?.measuredFPS = fps
                self?.lastLuma = luma
            }
        }

        let metrics = VisionMetrics(
            timestamp: now,
            luma: luma,
            previousLuma: previousLumaBeforeUpdate,
            roiMads: mads,
            fps: measuredFPSSnapshot
        )
        onMetrics?(metrics)
    }

    private var previousLumaBeforeUpdate: Double = 0
    private var measuredFPSSnapshot: Int = 0

    private func lastPublishedLuma(_ luma: Double) -> Double {
        previousLumaBeforeUpdate = previousLuma
        measuredFPSSnapshot = measuredFPS
        previousLuma = luma
        return luma
    }

    /// Y 평면만 성기게 읽어 평균 밝기(0~255)를 구합니다.
    private func averageLuma(_ buffer: CVPixelBuffer) -> Double {
        if CVPixelBufferGetPlaneCount(buffer) >= 1,
           let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
            let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            let stepX = max(1, width / 40)
            let stepY = max(1, height / 30)
            var sum = 0
            var count = 0
            var y = 0
            while y < height {
                let row = ptr.advanced(by: y * stride)
                var x = 0
                while x < width {
                    sum += Int(row[x])
                    count += 1
                    x += stepX
                }
                y += stepY
            }
            return count == 0 ? 0 : Double(sum) / Double(count)
        }

        // 혹시 BGRA로 들어오면 초록 채널을 밝기 대신 씁니다.
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return 0 }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let stepX = max(1, width / 40)
        let stepY = max(1, height / 30)
        var sum = 0
        var count = 0
        var y = 0
        while y < height {
            var x = 0
            while x < width {
                let offset = y * stride + x * 4
                sum += Int(ptr[offset + 1])
                count += 1
                x += stepX
            }
            y += stepY
        }
        return count == 0 ? 0 : Double(sum) / Double(count)
    }

    /// 각 감시 구역의 이전 장면 대비 평균 절대 차이(MAD)입니다.
    private func roiMeanAbsDiffs(_ buffer: CVPixelBuffer) -> [Double] {
        let rois = settings.rois
        guard !rois.isEmpty else {
            previousROIGray = []
            return []
        }

        var current: [[UInt8]] = []
        var diffs: [Double] = []
        current.reserveCapacity(rois.count)

        for (index, roi) in rois.enumerated() {
            let gray = sampleROI(buffer, roi: roi)
            current.append(gray)
            if index < previousROIGray.count, previousROIGray[index].count == gray.count, !gray.isEmpty {
                var total = 0
                for i in 0..<gray.count {
                    total += abs(Int(gray[i]) - Int(previousROIGray[index][i]))
                }
                diffs.append(Double(total) / Double(gray.count))
            } else {
                diffs.append(0)
            }
        }
        previousROIGray = current
        return diffs
    }

    /// 구역 안을 최대 24x18 칸으로만 읽어 이전 프레임과 비교합니다.
    private func sampleROI(_ buffer: CVPixelBuffer, roi: NormalizedRect) -> [UInt8] {
        let cols = 24
        let rows = 18
        var samples = [UInt8](repeating: 0, count: cols * rows)

        let plane = CVPixelBufferGetPlaneCount(buffer) >= 1
        let width = plane ? CVPixelBufferGetWidthOfPlane(buffer, 0) : CVPixelBufferGetWidth(buffer)
        let height = plane ? CVPixelBufferGetHeightOfPlane(buffer, 0) : CVPixelBufferGetHeight(buffer)
        let stride = plane ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0 else { return samples }

        let base: UnsafeMutableRawPointer?
        if plane {
            base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)
        } else {
            base = CVPixelBufferGetBaseAddress(buffer)
        }
        guard let base else { return samples }

        let x0 = Int(roi.x * Double(width))
        let y0 = Int(roi.y * Double(height))
        let rw = max(1, Int(roi.width * Double(width)))
        let rh = max(1, Int(roi.height * Double(height)))

        for row in 0..<rows {
            let py = min(height - 1, y0 + (row * rh) / rows)
            for col in 0..<cols {
                let px = min(width - 1, x0 + (col * rw) / cols)
                if plane {
                    let ptr = base.assumingMemoryBound(to: UInt8.self)
                    samples[row * cols + col] = ptr[py * stride + px]
                } else {
                    let ptr = base.assumingMemoryBound(to: UInt8.self)
                    samples[row * cols + col] = ptr[py * stride + px * 4 + 1]
                }
            }
        }
        return samples
    }
}

extension VisionSensorManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        handle(sampleBuffer: sampleBuffer)
    }
}
