import Foundation
import HealthKit

// HK 后台投递(2026-08-20,待办 4):新样本落库即唤醒 app,不依赖 BGAppRefresh 预算。
// BGAppRefresh 被停投时(强制退出/任务未完成罚停),这条链还能续命。
// 唤醒频率仍受系统节制,runCycle 自带 5 分钟防叠加,不会风暴。
final class BackgroundDelivery: @unchecked Sendable {
    static let shared = BackgroundDelivery()
    private let store = HealthCollector.shared.store
    private let lock = NSLock()
    private var started = false
    private var lastDeliveryRunAt = Date.distantPast

    private func tryClaimRescue(now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard now.timeIntervalSince(lastDeliveryRunAt) >= 60 else { return false }
        lastDeliveryRunAt = now
        return true
    }

    func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()

        for type in HealthCollector.shared.deliverySampleTypes {
            let q = HKObserverQuery(sampleType: type, predicate: nil) { _, completion, error in
                if let error {
                    WatchLog.log("delivery err \(type.identifier): \(error.localizedDescription)")
                    completion()
                    return
                }
                // 2026-12-21：距离上次真正成功/完成周期 <20 分钟时直接静默释放 completion，
                // 不记日志、不写 UserDefaults，彻底消灭 1 天 600+ 条观察者风暴。
                let lastOk = max(Status.shared.lastSuccess ?? .distantPast, Scheduler.lastActivityAt)
                if Date().timeIntervalSince(lastOk) < 20 * 60 {
                    completion()
                    return
                }
                // 同秒 12 个 observer 并发触发时，仅允许 1 个抢占执行救援采集
                guard self.tryClaimRescue() else {
                    completion()
                    return
                }
                WatchLog.log("delivery rescue wake \(type.identifier)")
                // completion 不能押在 runCycle 链尾：20s 可取消兜底保证绝不扣停投递预算
                let guard_ = CompletionGuard()
                let fallback = DispatchWorkItem {
                    if guard_.run(completion) {
                        WatchLog.log("observer completion forced \(type.identifier)")
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: fallback)
                Task {
                    await Scheduler.runCycle(foreground: false, skipCommand: true)
                    fallback.cancel()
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
