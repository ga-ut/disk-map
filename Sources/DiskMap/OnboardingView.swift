import SwiftUI

struct OnboardingView: View {
    @ObservedObject var explorer: Explorer
    @EnvironmentObject private var monitor: SpaceMonitor

    var body: some View {
        GeometryReader { bounds in
            ScrollView {
                VStack(spacing: 22) {
                    VStack(spacing: 9) {
                        Image(systemName: "rectangle.3.group.fill")
                            .font(.system(size: 42)).foregroundStyle(.teal).accessibilityHidden(true)
                        Text("정리 후보 찾기").font(.system(size: 28, weight: .semibold))
                        Text("큰 폴더부터 검사해 정리할 항목을 추천합니다. 직접 승인한 항목만 처리합니다.")
                            .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    if let space = monitor.reading { capacity(space) }
                    VStack(spacing: 12) {
                        HStack(spacing: 10) {
                            Button(action: explorer.startHomeCleanup) {
                                Label("홈 폴더 검사", systemImage: "house.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .help("내 홈 폴더와 하위 폴더에서 정리 후보를 찾습니다.")
                            Button(action: explorer.chooseCleanup) {
                                Label("다른 폴더 검사…", systemImage: "folder")
                            }.buttonStyle(.bordered)
                        }
                        .controlSize(.large)
                        Button("용량 지도만 열기…", action: explorer.choose)
                            .buttonStyle(.link).help("폴더를 선택해 지도를 탐색합니다. (⌘O)")
                    }
                    Label("macOS가 폴더 접근을 요청할 수 있습니다. 읽을 수 있는 범위에서만 검사합니다.",
                          systemImage: "lock")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: 520)
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: bounds.size.height)
            }
        }
        .onAppear { monitor.sample() }
    }

    private func capacity(_ space: DiskSpace) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Label("시동 디스크", systemImage: "internaldrive").font(.headline)
                Spacer()
                Text("여유 공간 \(byteText(space.free))")
                    .font(.title3.weight(.semibold)).monospacedDigit()
            }
            ProgressView(value: space.filled)
                .tint(space.filled >= 0.9 ? .orange : .teal)
                .accessibilityLabel("시동 디스크 사용률")
            HStack {
                Text("사용 중 \(byteText(space.total - space.free))")
                Spacer()
                Text("전체 \(byteText(space.total))")
            }.font(.callout).foregroundStyle(.secondary)
        }
        .padding(18)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }
}
