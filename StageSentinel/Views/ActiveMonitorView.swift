// Copyright © 2026 anyplan. All Rights Reserved.
// StageSentinel — 공연장 현장 감시용 iPad 앱
//
// 감시 모드 화면입니다. 배경은 완전 검정, 밝기는 아주 낮고,
// 카메라 미리보기는 없습니다. 실수로 화면을 눌러도 반응이 없고,
// 아래 버튼은 2초 이상 길게 눌러야만 동작합니다.

import SwiftUI
import UIKit

struct ActiveMonitorView: View {
    @EnvironmentObject private var controller: StageSentinelController
    @State private var savedBrightness: CGFloat = UIScreen.main.brightness

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 10) {
                Text("감시 모드")
                    .font(.caption)
                    .foregroundColor(Color(white: 0.28))

                statusLine("연결", controller.socket.state.rawValue)
                statusLine("상태", controller.isPaused ? "PAUSED" : "ACTIVE")
                statusLine("온도", controller.thermalText)
                statusLine("배터리", controller.batteryText)
                statusLine("카메라", controller.vision.isRunning ? "동작 \(controller.vision.measuredFPS)fps" : "정지")
                statusLine("마이크", controller.audio.isRunning ? "동작" : "정지")

                Text("최근 전송")
                    .font(.caption)
                    .foregroundColor(Color(white: 0.28))
                    .padding(.top, 12)

                if controller.recentLogs.isEmpty {
                    Text("아직 보낸 사건이 없습니다")
                        .font(.footnote)
                        .foregroundColor(Color(white: 0.22))
                } else {
                    ForEach(controller.recentLogs.prefix(3)) { item in
                        HStack(alignment: .top, spacing: 8) {
                            Text(item.acked ? (item.accepted == true ? "확인" : "거절") : "전송")
                                .foregroundColor(item.acked ? Color(red: 0.25, green: 0.45, blue: 0.25) : Color(white: 0.32))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(item.timeText)  \(item.code)")
                                Text(item.message)
                            }
                            .foregroundColor(Color(white: 0.34))
                        }
                        .font(.footnote)
                    }
                }

                Spacer()

                Text("아래 버튼은 2초 이상 누르고 있어야 합니다")
                    .font(.caption2)
                    .foregroundColor(Color(white: 0.18))

                HStack(spacing: 16) {
                    longPressControl(title: controller.isPaused ? "감지 재개" : "감지 일시정지") {
                        controller.togglePauseFromUI()
                    }
                    longPressControl(title: "설정 복귀") {
                        controller.returnToSetup()
                    }
                }
            }
            .padding(24)
        }
        // 일반 탭은 아무 일도 하지 않습니다.
        .contentShape(Rectangle())
        .onTapGesture { }
        .onAppear {
            savedBrightness = UIScreen.main.brightness
            UIScreen.main.brightness = 0.05
            UIApplication.shared.isIdleTimerDisabled = true
            controller.vision.detachPreview()
        }
        .onDisappear {
            UIScreen.main.brightness = savedBrightness
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .statusBarHidden(true)
    }

    private func statusLine(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .foregroundColor(Color(white: 0.26))
                .frame(width: 64, alignment: .leading)
            Text(value)
                .foregroundColor(Color(red: 0.28, green: 0.42, blue: 0.28))
            Spacer()
        }
        .font(.body)
    }

    /// 2초 이상 눌러야만 동작하는 버튼입니다.
    private func longPressControl(title: String, action: @escaping () -> Void) -> some View {
        Text(title)
            .font(.subheadline)
            .foregroundColor(Color(white: 0.30))
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(white: 0.18), lineWidth: 1)
            )
            .onLongPressGesture(minimumDuration: 2.0, perform: action)
    }
}
