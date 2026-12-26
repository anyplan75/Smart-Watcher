//
//  SpotCameraManager.swift
//  StageMobileEye
//
//  Copyright © 2026 anyplan. All Rights Reserved.
//
//  스팟 체크 때만 잠깐 켜는 카메라입니다.
//  - 평소에는 카메라 세션이 아예 없습니다(완전히 꺼짐).
//  - [스팟 체크] 화면을 열거나 큰 버튼을 누를 때만 켭니다.
//  - 사진 한 장을 찍어 가로 800px, JPEG 품질 70% 로 줄인 뒤 Base64 글자로 바꿉니다.
//  - 찍어서 보내고 나면 곧바로 끕니다. 상시 영상 전송이나 기기 안 실시간 AI 분석은 하지 않습니다.
//

@preconcurrency import AVFoundation
import UIKit

enum SpotCameraError: LocalizedError {
    case permissionDenied
    case unavailable
    case captureFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied: return "카메라 권한이 없습니다. 설정에서 허용해 주세요."
        case .unavailable: return "카메라를 켤 수 없습니다."
        case .captureFailed: return "사진을 찍지 못했습니다. 다시 눌러 주세요."
        }
    }
}

@MainActor
final class SpotCameraManager: ObservableObject {
    /// 보내는 사진 가로 크기(px)
    static let targetWidth: CGFloat = 800
    /// JPEG 품질 70%
    static let jpegQuality: CGFloat = 0.7
    /// 카메라를 막 켰을 때 노출이 맞을 때까지 기다리는 시간
    static let warmUpSeconds: Double = 0.4

    @Published private(set) var isRunning = false
    /// 미리보기 화면이 붙을 세션. 꺼져 있으면 nil 입니다.
    @Published private(set) var session: AVCaptureSession?

    private let sessionQueue = DispatchQueue(label: "com.anyplan.stagemobileeye.camera")
    private var photoOutput: AVCapturePhotoOutput?
    private var processor: PhotoCaptureProcessor?
    private var startedAt: Date?

    // MARK: - 켜기·끄기

    /// 카메라를 켭니다. 권한이 없으면 묻고, 거절되면 오류를 던집니다.
    func start() async throws {
        if isRunning { return }
        #if targetEnvironment(simulator)
        // 시뮬레이터에는 카메라가 없어 시험용 그림으로 흐름만 확인합니다.
        isRunning = true
        startedAt = Date()
        return
        #else
        guard await Self.requestPermission() else { throw SpotCameraError.permissionDenied }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else {
            throw SpotCameraError.unavailable
        }
        let newSession = AVCaptureSession()
        let output = AVCapturePhotoOutput()
        newSession.beginConfiguration()
        newSession.sessionPreset = .photo
        guard newSession.canAddInput(input), newSession.canAddOutput(output) else {
            newSession.commitConfiguration()
            throw SpotCameraError.unavailable
        }
        newSession.addInput(input)
        newSession.addOutput(output)
        output.maxPhotoQualityPrioritization = .speed
        newSession.commitConfiguration()

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            sessionQueue.async {
                newSession.startRunning()
                done.resume()
            }
        }
        session = newSession
        photoOutput = output
        isRunning = true
        startedAt = Date()
        #endif
    }

    /// 카메라를 완전히 끕니다. 세션과 입력·출력을 모두 놓아 줍니다.
    func stop() {
        guard isRunning || session != nil else { return }
        let oldSession = session
        session = nil
        photoOutput = nil
        processor = nil
        isRunning = false
        startedAt = nil
        guard let oldSession else { return }
        sessionQueue.async {
            oldSession.stopRunning()
            oldSession.beginConfiguration()
            oldSession.inputs.forEach { oldSession.removeInput($0) }
            oldSession.outputs.forEach { oldSession.removeOutput($0) }
            oldSession.commitConfiguration()
        }
    }

    // MARK: - 찍기

    /// 사진 한 장을 찍어 Base64 JPEG 로 돌려줍니다. 꺼져 있으면 켜서 찍습니다.
    /// 호출한 쪽은 보낸 뒤 stop() 을 불러 카메라를 끕니다.
    func captureBase64() async throws -> String {
        if !isRunning {
            try await start()
        }
        if let startedAt {
            let waited = Date().timeIntervalSince(startedAt)
            if waited < Self.warmUpSeconds {
                try? await Task.sleep(nanoseconds: UInt64((Self.warmUpSeconds - waited) * 1_000_000_000))
            }
        }

        #if targetEnvironment(simulator)
        let image = Self.simulatorTestImage()
        #else
        guard let output = photoOutput else { throw SpotCameraError.unavailable }
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            let processor = PhotoCaptureProcessor { result in
                continuation.resume(with: result)
            }
            self.processor = processor
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            settings.photoQualityPrioritization = .speed
            output.capturePhoto(with: settings, delegate: processor)
        }
        processor = nil
        guard let image = UIImage(data: data) else { throw SpotCameraError.captureFailed }
        #endif

        guard let jpeg = Self.resizedJPEG(image) else { throw SpotCameraError.captureFailed }
        return jpeg.base64EncodedString()
    }

    /// 가로 800px 로 줄이고(더 작으면 그대로) JPEG 70% 로 만듭니다.
    static func resizedJPEG(_ image: UIImage) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, targetWidth / size.width)
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: jpegQuality)
    }

    private static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    #if targetEnvironment(simulator)
    /// 시뮬레이터 전용 시험 그림입니다. 실제 기기 빌드에는 들어가지 않습니다.
    private static func simulatorTestImage() -> UIImage {
        let size = CGSize(width: 1200, height: 900)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.darkGray.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let text = "시뮬레이터 시험 사진" as NSString
            text.draw(
                at: CGPoint(x: 80, y: 400),
                withAttributes: [.font: UIFont.boldSystemFont(ofSize: 72), .foregroundColor: UIColor.white]
            )
        }
    }
    #endif
}

/// 사진 한 장의 결과를 받아 넘겨 주는 도우미입니다.
private final class PhotoCaptureProcessor: NSObject, AVCapturePhotoCaptureDelegate {
    private let completion: (Result<Data, Error>) -> Void
    private var finished = false

    init(completion: @escaping (Result<Data, Error>) -> Void) {
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard !finished else { return }
        finished = true
        if let data = photo.fileDataRepresentation(), error == nil {
            completion(.success(data))
        } else {
            completion(.failure(error ?? SpotCameraError.captureFailed))
        }
    }
}
