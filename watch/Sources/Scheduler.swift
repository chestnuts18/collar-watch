import Foundation
import WatchKit
import UserNotifications

// 后台刷新链。铁律:每次醒来先预约下一次再干活——采集/上传途中崩溃,
// 链条也不断。预约的 15 分钟是"最早不早于",实际间隔系统按预算给
// (带表盘小组件时最高一刻钟一档)。
enum Scheduler {
    static let interval: TimeInterval = 15 * 60

    static func scheduleNext() {
        WKApplication.shared().scheduleBackgroundRefresh(
            withPreferredDate: Date().addingTimeInterval(interval),
            userInfo: nil) { _ in }
    }

    // 指令检查(独立可调):runCycle 开头调,前台轻轮询也调。
    // 前台→直接开 workout session 实测;后台→只发本地通知
    // (watchOS 不允许后台启动 workout session,点通知进 app 即自动开测)。
    static func checkCommand(foreground: Bool) async {
        if let cmd = await CommandFetcher.fetch(),
           cmd.command == "measure_heart_rate",
           let cid = cmd.command_id {
            if LiveWorkoutManager.shared.activeSnapshot {
                let res = LiveWorkoutManager.shared.snapshotForMeasureCommand()
                await CommandFetcher.postResult(commandID: cid, result: res)
                CommandFetcher.markCompleted(cid)
                WatchLog.log("measure_heart_rate answered from live workout")
                return
            }
            if foreground {
                let secs = cmd.duration_seconds ?? 30
                await MainActor.run {
                    WorkoutMeasurer.shared.start(commandID: cid, duration: secs)
                }
            } else {
                CommandFetcher.notifyPickup()
            }
        }
    }

    // 一个完整采集上报周期:点测类增量 + 睡眠全量聚合,合批发送。
    // 进门先查指令;无指令→零动作,照旧采集上报。
    //
    // 超时兜底(2026-08-20 收缩):后台任务窗口只有几秒,HK 查询可能被系统挂起不回,
    // 串行链任何一环卡死都会让 POST 发不出去(18:37-20:00「有 GET 无 POST」案)。
    // collect 12s / sleep 10s 竞速,超时放弃该环但不挡上传与收尾。
    private static let cycleState = CycleState()
    static var lastActivityAt: Date { cycleState.lastCompletedAt }
    static var isServerWorkoutActive: Bool { cycleState.isServerWorkoutActive() }
    static func setServerWorkoutActive(_ active: Bool) {
        cycleState.setServerWorkoutActive(active)
    }

    static func runCycle(foreground: Bool = true, skipCommand: Bool = false, force: Bool = false) async {
        // 链自愈(2026-09-03; 2026-12-21 加锁防连打):任何唤醒发现 45 分钟没 bg wake
        // 且距上次 re-arm > 15 分钟才重排一次,把 15 分钟主链接回来。
        if let gapSec = cycleState.shouldRearmBgChain(lastBgWake: Status.shared.lastBackgroundWake) {
            Scheduler.scheduleNext()
            WatchLog.log("bg chain re-armed (last wake \(gapSec)s ago)")
        }
        // 防重入 + 3 分钟冷却(2026-12-21 修):
        // - 正在运行且 <45s 跳过(避免并发抢跑),超过 45s 视为被系统异常中断自动解锁;
        // - 非 force 模式距上次真正完成上传 <180s 跳过;前台抬腕/手动上报/测完传 force=true 绕过冷却;
        // - collect 超时或上传抛错不刷新冷却时间戳,不锁定下一轮。
        if let skipReason = cycleState.tryEnter(force: force) {
            WatchLog.log("runCycle skip (\(skipReason))")
            return
        }
        var sendSucceeded = false
        defer { cycleState.finish(succeeded: sendSucceeded) }

        let t0 = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }
        WatchLog.log("runCycle begin")

        if !skipCommand {
            await checkCommand(foreground: foreground)
        }

        var samples: [Sample] = []
        var anchors: [String: Data] = [:]
        if let r = await withTimeout(12, { await HealthCollector.shared.collect() }) {
            (samples, anchors) = (r.0, r.1)
            WatchLog.log("collect done n=\(samples.count) \(ms())ms")
        } else {
            WatchLog.log("collect timeout \(ms())ms — abort cycle")
            return
        }

        let sleep: [Sample]
        let sleepSigs: [String]
        if let r = await withTimeout(10, { await SleepAggregator.collect(store: HealthCollector.shared.store) }) {
            (sleep, sleepSigs) = (r.samples, r.pendingSigs)
            WatchLog.log("sleep done n=\(sleep.count) \(ms())ms")
        } else {
            WatchLog.log("sleep timeout \(ms())ms — send without sleep")
            (sleep, sleepSigs) = ([], [])
        }

        // 上传回归作者原版（2026-09-03）：前后台统一 background URLSession
        // 发完即走——窗口内只花写文件+resume 的时间，传输由系统后台完成，
        // didComplete 收尾 commit。
        do {
            try Uploader.shared.send(samples: samples + sleep, pendingAnchors: anchors, pendingSleepSigs: sleepSigs)
            sendSucceeded = true
        } catch {
            Status.shared.note(failure: -1, message: error.localizedDescription)
            WatchLog.log("send error: \(error.localizedDescription)")
        }
        WatchLog.log("runCycle end \(ms())ms")
    }
}

private final class CycleState: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = false
    private var inFlightSince = Date.distantPast
    private var lastCompletedCycleAt = Date.distantPast
    private var lastRearmAt = Date.distantPast
    private var serverWorkoutActive = false
    private var serverWorkoutUpdatedAt = Date.distantPast

    func setServerWorkoutActive(_ active: Bool, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        serverWorkoutActive = active
        serverWorkoutUpdatedAt = now
    }

    func isServerWorkoutActive(now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard serverWorkoutActive else { return false }
        return now.timeIntervalSince(serverWorkoutUpdatedAt) < 3 * 3600
    }

    var lastCompletedAt: Date {
        lock.lock(); defer { lock.unlock() }
        return lastCompletedCycleAt
    }

    func shouldRearmBgChain(lastBgWake: Date?, now: Date = Date()) -> Int? {
        guard let lastBgWake else { return nil }
        let gap = now.timeIntervalSince(lastBgWake)
        guard gap > 45 * 60 else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard now.timeIntervalSince(lastRearmAt) > 15 * 60 else { return nil }
        lastRearmAt = now
        return Int(gap)
    }

    func tryEnter(force: Bool, now: Date = Date()) -> String? {
        lock.lock(); defer { lock.unlock() }
        if inFlight && now.timeIntervalSince(inFlightSince) < 45 {
            return "inFlight \(Int(now.timeIntervalSince(inFlightSince)))s"
        }
        if !force && now.timeIntervalSince(lastCompletedCycleAt) < 180 {
            return "cooldown \(Int(now.timeIntervalSince(lastCompletedCycleAt)))s"
        }
        inFlight = true
        inFlightSince = now
        return nil
    }

    func finish(succeeded: Bool, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        inFlight = false
        if succeeded {
            lastCompletedCycleAt = now
        }
    }
}

// 后台任务完成器:setTaskCompletedWithSnapshot 只能喊一次(2026-08-20)。
final class TaskCompleter: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    @discardableResult
    func complete(_ task: WKRefreshBackgroundTask) -> Bool {
        lock.lock()
        guard !done else { lock.unlock(); return false }
        done = true
        lock.unlock()
        task.setTaskCompletedWithSnapshot(false)
        return true
    }
}

private final class FetchCompletionGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let handler: (WKBackgroundFetchResult) -> Void

    init(_ handler: @escaping (WKBackgroundFetchResult) -> Void) {
        self.handler = handler
    }

    @discardableResult
    func complete(_ result: WKBackgroundFetchResult) -> Bool {
        lock.lock()
        guard !done else { lock.unlock(); return false }
        done = true
        lock.unlock()
        DispatchQueue.main.async {
            self.handler(result)
        }
        return true
    }
}

final class ExtensionDelegate: NSObject, WKApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching() {
        Scheduler.scheduleNext()   // 前台启动重建链,后台链断掉时的自愈入口
        BackgroundDelivery.shared.start()  // HK 后台投递:数据变化即唤醒(2026-08-20)
        // APNs 静默心跳(2026-08-21 作者路线):注册拿 token,服务器每 15 分钟
        // 发一条静默推送免点击拉起跑一轮上传;token 随每次上传带回服务器
        WKApplication.shared().registerForRemoteNotifications()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // 通知权限状态留痕(2026-08-21 排查:授权框从未弹过,状态全靠日志定位)
        center.getNotificationSettings { s in
            WatchLog.log("notif status at launch \(s.authorizationStatus.rawValue)")
        }
        // 本地通知授权(后台撞见指令时提醒佩戴者,点通知直接进 app)
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        // 电池监控(2026-09-15 修):默认关闭时 batteryLevel 恒返回 -1.0 ——
        // 服务端 0<=battery<=1 过滤把 -1 当脏数据静默丢弃,导致电量告警
        // 自上线(08-20)起从未生效(26 天零触发)。必须显式开启。
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        WatchLog.log("battery monitoring on")
    }

    func handleActiveWorkoutRecovery() {
        LiveWorkoutManager.shared.recoverActiveWorkout()
    }

    // 前台也显示横幅(2026-08-21):没有这个回调,app 在前台时推送横幅被吞
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func didRegisterForRemoteNotifications(withDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        UserDefaults.standard.set(hex, forKey: "apns.token")
        WatchLog.log("apns token ok")
    }

    func didFailToRegisterForRemoteNotificationsWithError(_ error: Error) {
        WatchLog.log("apns token fail \(error.localizedDescription)")
    }

    // 静默推送唤醒(2026-08-21；2026-12-21 根本修复):
    // 绝不能刚进来就喊 completionHandler —— 否则 watchOS 不到 1 秒就把进程冻结，
    // 导致 runCycle 被冻在半路长达 15 分钟。等采集并提交 background URLSession
    // 后再回调 .newData，同时挂 22s 安全兜底（.noData）防止超 30s 窗口被罚。
    func didReceiveRemoteNotification(
        _ userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (WKBackgroundFetchResult) -> Void
    ) {
        WatchLog.log("apns wake received")
        let guard_ = FetchCompletionGuard(completionHandler)
        let fallback = DispatchWorkItem {
            if guard_.complete(.noData) {
                WatchLog.log("apns wake forced completed")
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 22, execute: fallback)
        Task {
            await withTimeout(20) {
                await Scheduler.runCycle(foreground: false, skipCommand: true)
            }
            fallback.cancel()
            if guard_.complete(.newData) {
                WatchLog.log("apns wake completed")
            }
        }
    }

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            switch task {
            case let refresh as WKApplicationRefreshBackgroundTask:
                Scheduler.scheduleNext()
                Status.shared.noteBackgroundWake(Date())   // 真机验收定时链的观测点
                WatchLog.log("bg wake refresh")
                // 独立兜底(2026-08-20; 2026-12-21 改为可取消):24s 必喊完成,
                // 正常完成时先取消 fallback 避免误打超时日志。
                let completer = TaskCompleter()
                let fallback = DispatchWorkItem {
                    if completer.complete(refresh) {
                        WatchLog.log("bg task forced completed")
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 24, execute: fallback)
                Task {
                    await withTimeout(24) { await Scheduler.runCycle(foreground: false) }
                    fallback.cancel()
                    if completer.complete(refresh) {
                        WatchLog.log("bg task completed")
                    }
                }
            case let urlTask as WKURLSessionRefreshBackgroundTask:
                Uploader.shared.pendingSessionTask = {
                    urlTask.setTaskCompletedWithSnapshot(false)
                }
                Uploader.shared.reconnectBackgroundSession()
                WatchLog.log("bg wake urlsession")
            default:
                task.setTaskCompletedWithSnapshot(false)
            }
        }
    }
}
