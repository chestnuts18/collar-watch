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
    // collect 12s / sleep 10s 竞速,超时放弃该环但不挡上传与收尾——
    // 旧 30s/20s/90s 超出窗口,任务未完成被系统停投(08-19 停投 5h 案)。
    static var lastCycleStart = Date.distantPast

    static func runCycle(foreground: Bool = true, skipCommand: Bool = false) async {
        // 链自愈(2026-09-03):bg refresh 链只有 handle 会续约,handle 又依赖
        // 系统唤醒——预算被扣/重装后链死。任何唤醒(投递/APNs/前台)发现
        // 45 分钟没 bg wake 就重排一次,把 15 分钟主链接回来。
        if let lastBg = Status.shared.lastBackgroundWake,
           Date().timeIntervalSince(lastBg) > 45 * 60 {
            Scheduler.scheduleNext()
            WatchLog.log("bg chain re-armed (last wake \(Int(Date().timeIntervalSince(lastBg)))s ago)")
        }
        // 守夜自愈(2026-09-02):每次唤醒(APNs/后台刷新/前台)都检查循环死活,
        // nightLoop 冻死时强制收尾,防 workout session 泄漏(09-02 泄漏 6.5h 案)
        await WorkoutMeasurer.shared.recoverNightWatchIfStale()
        // 防叠加:5 分钟内刚启动过 → 上一周期可能冻结未死(窗口耗尽被挂起),
        // 别叠新周期;旧周期恢复后自行收尾,或由 handle 的 24s 兜底收割。
        let since = Date().timeIntervalSince(lastCycleStart)
        if since < 300 {
            WatchLog.log("runCycle skip (prev in flight \(Int(since))s)")
            return
        }
        lastCycleStart = Date()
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
        if let r = await withTimeout(10, { await SleepAggregator.collect(store: HealthCollector.shared.store) }) {
            sleep = r
            WatchLog.log("sleep done n=\(sleep.count) \(ms())ms")
        } else {
            WatchLog.log("sleep timeout \(ms())ms — send without sleep")
            sleep = []
        }

        // 上传回归作者原版（2026-09-03）：前后台统一 background URLSession
        // 发完即走——窗口内只花写文件+resume 的时间，传输由系统后台完成，
        // didComplete 收尾 commit。08-19 的 sendSync 同步等待（最坏 34s）
        // 把单轮撑爆 24s 窗口、任务超窗被系统罚停预算——「手点才报」的元凶。
        // 端点切换不丢：fetch/didComplete 的失败路径仍会探另一端。
        do {
            try Uploader.shared.send(samples: samples + sleep, pendingAnchors: anchors)
        } catch {
            Status.shared.note(failure: -1, message: error.localizedDescription)
            WatchLog.log("send error: \(error.localizedDescription)")
        }
        WatchLog.log("runCycle end \(ms())ms")
    }
}

// 后台任务完成器:setTaskCompletedWithSnapshot 只能喊一次(2026-08-20)。
final class TaskCompleter {
    private var done = false
    private let lock = NSLock()
    func complete(_ task: WKRefreshBackgroundTask) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return }
        done = true
        task.setTaskCompletedWithSnapshot(false)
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
        // 与守夜低电保护自上线(08-20)起从未生效(26 天零触发)。
        // 必须显式开启;放冷启动入口,覆盖进程内全部读取点
        // (Uploader×3 + WorkoutMeasurer 守夜循环)。
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        WatchLog.log("battery monitoring on")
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

    // 静默推送唤醒(2026-08-21):系统给 30s 窗口跑 fetch,完成回调绝不能押在
    // 周期链尾(同 TaskCompleter 思路)——立刻完成,Task 自行跑一轮上传。
    // 划掉 app 时系统不唤醒(作者实测同款限制),此路不通时守夜模式兜底。
    func didReceiveRemoteNotification(
        _ userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (WKBackgroundFetchResult) -> Void
    ) {
        WatchLog.log("apns wake received")
        completionHandler(.newData)
        Task {
            await Scheduler.runCycle(foreground: false, skipCommand: true)
        }
    }

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            switch task {
            case let refresh as WKApplicationRefreshBackgroundTask:
                Scheduler.scheduleNext()
                Status.shared.noteBackgroundWake(Date())   // 真机验收定时链的观测点
                WatchLog.log("bg wake refresh")
                // 独立兜底(2026-08-20):24s 必喊完成,不押在 runCycle 链尾——
                // 任务未完成系统会停投后续唤醒(08-19 停投 5h 案),进程活着就必须完成。
                let completer = TaskCompleter()
                DispatchQueue.global().asyncAfter(deadline: .now() + 24) {
                    WatchLog.log("bg task forced completed")
                    completer.complete(refresh)
                }
                Task {
                    await withTimeout(24) { await Scheduler.runCycle(foreground: false) }
                    WatchLog.log("bg task completed")
                    completer.complete(refresh)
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
