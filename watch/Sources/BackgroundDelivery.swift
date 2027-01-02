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
                if LiveWorkoutManager.shared.activeSnapshot {
                    completion()
                    return
                }
                // 2026-12-21：距离上次真正成功/完成周期 <20 分钟时直接静默释放 completion；
                // 2026-12-24：运动状态放行——心率样本在 3~20 分钟窗口内，若最新心率 ≥110 且在 5 分钟内，
                // 或服务端已标记正在运动中，放行 1 次抢占同步，平时静息仍保持 20 分钟省电门。
                let lastOk = max(Status.shared.lastSuccess ?? .distantPast, Scheduler.lastActivityAt)
                let age = Date().timeIntervalSince(lastOk)
                let isHR = (type.identifier == HKQuantityTypeIdentifier.heartRate.rawValue)
                if age < 20 * 60 {
                    if !isHR || age < 3 * 60 {
                        completion()
                        return
                    }
                    let guard_ = CompletionGuard()
                    let fallback = DispatchWorkItem {
                        if guard_.run(completion) {
                            WatchLog.log("observer completion forced \(type.identifier)")
                        }
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: fallback)
                    Task(priority: .userInitiated) {
                        let latest = await HealthCollector.shared.fetchLatestHeartRate(timeout: 1.5)
                        let recentHighHR = latest.map {
                            Date().timeIntervalSince($0.at) < 5 * 60 && $0.bpm >= 110
                        } ?? false
                        if (recentHighHR || Scheduler.isServerWorkoutActive), self.tryClaimRescue() {
                            WatchLog.log("delivery workout/high-hr wake bpm=\(Int(latest?.bpm ?? 0)) srv=\(Scheduler.isServerWorkoutActive)")
                            await withTimeout(16) {
                                await Scheduler.runCycle(foreground: false, skipCommand: true)
                            }
                        }
                        fallback.cancel()
                        _ = guard_.run(completion)
                    }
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
