//
//  VoiceQueryRecorder.swift
//  StageMobileEye
//
//  Copyright © 2026 anyplan. All Rights Reserved.
//
//  큰 버튼을 길게 누르는 동안만 마이크를 켜고, 한국어 음성을 글자로 바꿉니다(Speech).
//  손을 떼면 바로 마이크를 끄고 그때까지의 글자를 돌려줍니다.
//  평소에는 마이크를 켜지 않습니다. 녹음 파일을 저장하지 않습니다.
//

import AVFoundation
import Speech

@MainActor
final class VoiceQueryRecorder: ObservableObject {
    /// 지금까지 받아쓴 글자
    @Published private(set) var transcript = ""
    @Published private(set) var isRecording = false
    /// 권한 거절 같은 안내
    @Published private(set) var notice: String?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ko-KR"))
    private var audioEngine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    /// 손을 뗐는데 권한 확인이 늦게 끝나면 녹음을 시작하지 않게 합니다.
    private var wantsRecording = false

    /// 누르기 시작할 때 부릅니다.
    func begin() async {
        wantsRecording = true
        transcript = ""
        notice = nil
        guard await Self.requestPermissions() else {
            notice = "마이크·음성 인식 권한이 없어 기본 질의로 보냅니다."
            return
        }
        guard wantsRecording, !isRecording else { return }
        guard let recognizer, recognizer.isAvailable else {
            notice = "지금은 음성 인식을 쓸 수 없어 기본 질의로 보냅니다."
            return
        }

        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .allowBluetoothHFP])
            try audio.setActive(true, options: .notifyOthersOnDeactivation)

            let engine = AVAudioEngine()
            let newRequest = SFSpeechAudioBufferRecognitionRequest()
            newRequest.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition {
                newRequest.requiresOnDeviceRecognition = true
            }
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                newRequest.append(buffer)
            }
            engine.prepare()
            try engine.start()

            recognitionTask = recognizer.recognitionTask(with: newRequest) { [weak self] result, _ in
                guard let text = result?.bestTranscription.formattedString else { return }
                Task { @MainActor in
                    self?.transcript = text
                }
            }
            audioEngine = engine
            request = newRequest
            isRecording = true
        } catch {
            notice = "마이크를 켜지 못해 기본 질의로 보냅니다."
            cleanUp()
        }
    }

    /// 손을 뗄 때 부릅니다. 마지막 글자가 들어올 틈을 잠깐 준 뒤 돌려줍니다.
    func finish() async -> String {
        wantsRecording = false
        guard isRecording else { return transcript }
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        try? await Task.sleep(nanoseconds: 400_000_000)
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        cleanUp()
        return text
    }

    private func cleanUp() {
        recognitionTask?.cancel()
        recognitionTask = nil
        request = nil
        if let engine = audioEngine, engine.isRunning {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        audioEngine = nil
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private static func requestPermissions() async -> Bool {
        let speechOK: Bool = await withCheckedContinuation { done in
            SFSpeechRecognizer.requestAuthorization { status in
                done.resume(returning: status == .authorized)
            }
        }
        guard speechOK else { return false }
        return await withCheckedContinuation { done in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                done.resume(returning: granted)
            }
        }
    }
}
