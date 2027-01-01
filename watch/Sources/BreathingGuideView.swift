import SwiftUI
import WatchKit

/// 1 分钟手腕触感呼吸引导（5 轮 × 12s：吸气 4s → 屏住 2s → 呼气 6s）。
struct BreathingGuideView: View {
    @Environment(\.dismiss) private var dismiss

    private enum Phase {
        case inhale
        case hold
        case exhale
        case done

        var title: String {
            switch self {
            case .inhale: return "慢慢吸气"
            case .hold: return "轻轻屏住"
            case .exhale: return "缓缓呼气"
            case .done: return "喘匀了"
            }
        }
    }

    private let totalRounds = 5
    private let iceLakeBlue = Color(red: 0.357, green: 0.553, blue: 0.937)

    @State private var phase: Phase = .inhale
    @State private var round = 1
    @State private var secondsLeft = 4
    @State private var circleScale: CGFloat = 0.52
    @State private var runnerTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("喘口气 · \(min(round, totalRounds))/\(totalRounds)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("结束") {
                    runnerTask?.cancel()
                    dismiss()
                }
                .font(.caption2)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)

            Spacer(minLength: 0)

            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [iceLakeBlue.opacity(0.65), iceLakeBlue.opacity(0.14)],
                            center: .center,
                            startRadius: 4,
                            endRadius: 52
                        )
                    )
                    .frame(width: 96, height: 96)
                    .scaleEffect(circleScale)

                VStack(spacing: 2) {
                    Text(phase.title)
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    if phase != .done {
                        Text("\(secondsLeft)s")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
            }
            .frame(height: 102)

            Text(phase == .done ? "心跳慢慢稳下来啦，有我在。" : "闭上眼跟着手腕震动节奏走")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .onAppear { startSession() }
        .onDisappear { runnerTask?.cancel() }
    }

    private func startSession() {
        runnerTask?.cancel()
        runnerTask = Task {
            for r in 1...totalRounds {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    round = r
                    phase = .inhale
                    secondsLeft = 4
                    withAnimation(.easeInOut(duration: 4.0)) {
                        circleScale = 1.0
                    }
                    WKInterfaceDevice.current().play(.directionUp)
                }
                for sec in stride(from: 4, through: 1, by: -1) {
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        secondsLeft = sec
                        if sec == 2 {
                            WKInterfaceDevice.current().play(.directionUp)
                        }
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }

                guard !Task.isCancelled else { return }
                await MainActor.run {
                    phase = .hold
                    secondsLeft = 2
                    WKInterfaceDevice.current().play(.click)
                }
                for sec in stride(from: 2, through: 1, by: -1) {
                    guard !Task.isCancelled else { return }
                    await MainActor.run { secondsLeft = sec }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }

                guard !Task.isCancelled else { return }
                await MainActor.run {
                    phase = .exhale
                    secondsLeft = 6
                    withAnimation(.easeInOut(duration: 6.0)) {
                        circleScale = 0.52
                    }
                    WKInterfaceDevice.current().play(.directionDown)
                }
                for sec in stride(from: 6, through: 1, by: -1) {
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        secondsLeft = sec
                        if sec == 3 {
                            WKInterfaceDevice.current().play(.directionDown)
                        }
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }

            guard !Task.isCancelled else { return }
            await MainActor.run {
                phase = .done
                WKInterfaceDevice.current().play(.success)
            }
            await WatchSummaryClient.shared.refresh(reloadWidget: true)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { dismiss() }
        }
    }
}
