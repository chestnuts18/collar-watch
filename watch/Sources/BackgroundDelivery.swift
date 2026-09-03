import Foundation
import HealthKit

// HK 后台投递(2026-08-20,待办 4):新样本落库即唤醒 app,不依赖 BGAppRefresh 预算。
// BGAppRefresh 被停投时(强制退出/任务未完成罚停),这条链还能续命。
// 唤醒频率仍受系统节制,runCycle 自带 5 分钟防叠加,不会风暴。
final class BackgroundDelivery {
    static let shared = BackgroundDelivery()
    private let store = HealthCollector.shared.store
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        for type in HealthCollector.shared.deliverySampleTypes {
            let q = HKObserverQuery(sampleType: type, predicate: nil) { _, completion, error in
                if let error {
                    WatchLog.log("delivery err \(type.identifier): \(error.localizedDescription)")
                    completion()
                    return
                }
                WatchLog.log("bg delivery wake \(type.identifier)")
                // completion 不能押在 runCycle 链尾(内含 sendSync 同步 POST,最坏 37s):
                // Apple 文档明确 completion 不回 → 系统停止/暂停后台投递。
                // 20s 独立强制兜底 + 线程安全单次调用(2026-08-20 加,对齐 TaskCompleter)。
                let guard_ = CompletionGuard()
                DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
                    if guard_.run(completion) {
                        WatchLog.log("observer completion forced \(type.identifier)")
                    }
                }
                Task {
                    // 改回作者单源节奏（2026-09-03）：HK 投递不再无条件跑 runCycle——
                    // 13 类 .immediate 投递一天 555 次唤醒，抢设 lastCycleStart 后
                    // bg refresh 15m 主链和 APNs 全被 300s 防叠加挡掉（09-03 实锤：
                    // 555 次投递唤醒只换来 20 次 runCycle、13 次 POST）。
                    // 投递职责降级为「bg refresh 疑似停投时的续命」：45 分钟没有
                    // bg wake 才由投递跑一轮（08-19 停投 5h 案的对冲）。
                    if let lastBg = Status.shared.lastBackgroundWake,
                       Date().timeIntervalSince(lastBg) < 45 * 60 {
                        WatchLog.log("delivery wake quiet \(type.identifier)")
                    } else {
                        await Scheduler.runCycle(foreground: false)
                    }
                    if guard_.run(completion) {
                        WatchLog.log("observer completion after cycle \(type.identifier)")
                    }
                }
            }
            store.execute(q)
            // 降频（2026-09-03）：13 类全 .immediate 是唤醒风暴源头（555 次/天），
            // 心率保留 .immediate（异常告警最要紧），其余 .hourly——投递链只做续命
            // 备用，15 分钟主节奏由 bg refresh 链给。
            let freq: HKUpdateFrequency =
                (type.identifier == HKQuantityTypeIdentifier.heartRate.rawValue)
                ? .immediate : .hourly
            store.enableBackgroundDelivery(for: type, frequency: freq) { ok, error in
                WatchLog.log("delivery enable \(type.identifier) freq=\(freq.rawValue) ok=\(ok)" +
                             (error.map { " err=\($0.localizedDescription)" } ?? ""))
            }
        }
    }
}

// observer completion 守卫:线程安全、只执行一次。
// run() 返回本次是否真的执行了(供日志区分"正常收尾/强制兜底")。
final class CompletionGuard {
    private var done = false
    private let lock = NSLock()
    func run(_ completion: @escaping () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return false }
        done = true
        completion()
        return true
    }
}
