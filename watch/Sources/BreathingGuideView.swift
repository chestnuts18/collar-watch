import Combine
import Foundation
import SwiftUI
import WatchKit

@MainActor
final class BreathingSessionController: NSObject, ObservableObject, WKExtendedRuntimeSessionDelegate {
    enum Phase {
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

    let totalRounds = 5
    private let roundDuration = 12
    private let totalDuration = 60

    @Published var phase: Phase = .inhale
    @Published var round = 1
    @Published var secondsLeft = 4
    @Published var circleScale: CGFloat = 0.52
    @Published var shouldDismiss = false

    private var startDate: Date?
    private var timer: Timer?
    private var dismissTask: Task<Void, Never>?
    private var wakeAnimTask: Task<Void, Never>?
    private var extendedSession: WKExtendedRuntimeSession?
    private var lastProcessedSecond = -1
    private var isStopped = false
    private var isCompleted = false

    func start() {
        timer?.invalidate()
        timer = nil
        dismissTask?.cancel()
        dismissTask = nil
        wakeAnimTask?.cancel()
        wakeAnimTask = nil

        isStopped = false
        isCompleted = false
        shouldDismiss = false
        phase = .inhale
        round = 1
        secondsLeft = 4
        circleScale = 0.52
        lastProcessedSecond = -1
        startDate = Date()

        startExtendedSession()
        tick()

        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        t.tolerance = 0.05
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        isStopped = true
        timer?.invalidate()
        timer = nil
        dismissTask?.cancel()
        dismissTask = nil
        wakeAnimTask?.cancel()
        wakeAnimTask = nil

        if let session = extendedSession {
            session.delegate = nil
            if session.state == .running || session.state == .scheduled {
                session.invalidate()
            }
            extendedSession = nil
        }
    }

    func ensureExtendedSessionIfActive() {
        guard !isStopped, !isCompleted, startDate != nil else { return }
        if extendedSession == nil ||
            (extendedSession?.state != .running && extendedSession?.state != .scheduled) {
            WatchLog.log("breathing extended session re-arm on active")
            startExtendedSession()
        }
        tick()
    }

    func syncVisualForWake() {
        tick()
        guard !isStopped, !isCompleted, let start = startDate else { return }
        let elapsed = max(0, Date().timeIntervalSince(start))
        guard elapsed < Double(totalDuration) else { return }

        let inRoundExact = elapsed.truncatingRemainder(dividingBy: Double(roundDuration))
        wakeAnimTask?.cancel()
        wakeAnimTask = nil

        if inRoundExact < 4.0 {
            let p = max(0.0, min(1.0, inRoundExact / 4.0))
            circleScale = 0.52 + (1.0 - 0.52) * CGFloat(p)
            let rem = max(0.1, 4.0 - inRoundExact)
            wakeAnimTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, !Task.isCancelled, !self.isStopped, !self.isCompleted else { return }
                withAnimation(.easeInOut(duration: rem)) {
                    self.circleScale = 1.0
                }
            }
        } else if inRoundExact < 6.0 {
            circleScale = 1.0
        } else {
            let p = max(0.0, min(1.0, (inRoundExact - 6.0) / 6.0))
            circleScale = 1.0 - (1.0 - 0.52) * CGFloat(p)
            let rem = max(0.1, 12.0 - inRoundExact)
            wakeAnimTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, !Task.isCancelled, !self.isStopped, !self.isCompleted else { return }
                withAnimation(.easeInOut(duration: rem)) {
                    self.circleScale = 0.52
                }
            }
        }
    }

    private func startExtendedSession() {
        if let existing = extendedSession {
            if existing.state == .running || existing.state == .scheduled {
                return
            }
            existing.delegate = nil
        }
        let session = WKExtendedRuntimeSession()
        session.delegate = self
        extendedSession = session
        session.start()
        WatchLog.log("breathing extended session start")
    }

    private func tick() {
        guard !isStopped, !isCompleted, let start = startDate else { return }
        let sec = max(0, Int(Date().timeIntervalSince(start)))
        guard sec != lastProcessedSecond else { return }

        if sec >= totalDuration {
            lastProcessedSecond = sec
            completeSession()
            return
        }

        let prevSec = lastProcessedSecond
        lastProcessedSecond = sec

        let r = (sec / roundDuration) + 1
        let inRound = sec % roundDuration
        let enteringNewRound = prevSec < 0 || (prevSec / roundDuration) != (sec / roundDuration)
        round = min(r, totalRounds)

        if inRound < 4 {
            let rem = 4 - inRound
            let enterPhase = enteringNewRound || phase != .inhale
            phase = .inhale
            secondsLeft = rem
            if enterPhase {
                withAnimation(.easeInOut(duration: Double(rem))) {
                    circleScale = 1.0
                }
                WKInterfaceDevice.current().play(.directionUp)
            } else if inRound == 2 {
                WKInterfaceDevice.current().play(.directionUp)
            }
        } else if inRound < 6 {
            let rem = 6 - inRound
            let enterPhase = enteringNewRound || phase != .hold
            phase = .hold
            secondsLeft = rem
            if enterPhase {
                circleScale = 1.0
                WKInterfaceDevice.current().play(.click)
            }
        } else {
            let rem = 12 - inRound
            let enterPhase = enteringNewRound || phase != .exhale
            phase = .exhale
            secondsLeft = rem
            if enterPhase {
                withAnimation(.easeInOut(duration: Double(rem))) {
                    circleScale = 0.52
                }
                WKInterfaceDevice.current().play(.directionDown)
            } else if inRound == 9 {
                WKInterfaceDevice.current().play(.directionDown)
            }
        }
    }

    private func completeSession() {
        guard !isCompleted else { return }
        isCompleted = true
        timer?.invalidate()
        timer = nil
        wakeAnimTask?.cancel()
        wakeAnimTask = nil

        phase = .done
        secondsLeft = 0
        withAnimation(.easeInOut(duration: 0.4)) {
            circleScale = 0.72
        }
        WKInterfaceDevice.current().play(.success)
        WatchLog.log("breathing session completed")

        Task {
            await WatchSummaryClient.shared.refresh(reloadWidget: true)
        }

        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled, !self.isStopped else { return }
            self.stop()
            self.shouldDismiss = true
        }
    }

    // MARK: - WKExtendedRuntimeSessionDelegate

    nonisolated func extendedRuntimeSessionDidStart(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        WatchLog.log("breathing extended session didStart")
    }

    nonisolated func extendedRuntimeSessionWillExpire(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        WatchLog.log("breathing extended session willExpire")
    }

    nonisolated func extendedRuntimeSession(
        _ extendedRuntimeSession: WKExtendedRuntimeSession,
        didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason,
        error: Error?
    ) {
        let errDesc = error?.localizedDescription ?? "none"
        WatchLog.log("breathing extended session invalidated reason=\(reason.rawValue) err=\(errDesc)")
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.extendedSession === extendedRuntimeSession {
                self.extendedSession = nil
            }
        }
    }
}

/// 1 分钟手腕触感呼吸引导（5 轮 × 12s：吸气 4s → 屏住 2s → 呼气 6s）。
struct BreathingGuideView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    @StateObject private var controller = BreathingSessionController()
    private let iceLakeBlue = Color(red: 0.357, green: 0.553, blue: 0.937)

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("喘口气 · \(min(controller.round, controller.totalRounds))/\(controller.totalRounds)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("结束") {
                    controller.stop()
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
                    .scaleEffect(controller.circleScale)
                    .opacity(isLuminanceReduced ? 0.45 : 1.0)

                VStack(spacing: 2) {
                    Text(controller.phase.title)
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    if controller.phase != .done {
                        Text("\(controller.secondsLeft)s")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
            }
            .frame(height: 102)

            Text(controller.phase == .done ? "心跳慢慢稳下来啦，有我在。" : "闭上眼跟着手腕震动节奏走")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .onAppear { controller.start() }
        .onDisappear { controller.stop() }
        .onChange(of: controller.shouldDismiss) { _, shouldDismiss in
            if shouldDismiss {
                dismiss()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                controller.ensureExtendedSessionIfActive()
            }
        }
        .onChange(of: isLuminanceReduced) { oldVal, newVal in
            if oldVal && !newVal {
                controller.syncVisualForWake()
            }
        }
    }
}
