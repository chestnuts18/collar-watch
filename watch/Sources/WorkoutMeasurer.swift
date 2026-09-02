import Foundation
import HealthKit
import WatchKit
import UserNotifications

// workout session 实测。Apple SpeedySloth 标准路线:
// HKWorkoutSession + HKLiveWorkoutBuilder,短时高频心率采样(每几秒一个),
// 结束 endCollection → discardWorkout——训练记录不落库,健身三环零污染;
// 心率样本本身照常写入 HealthKit,由增量上报链路自动带走。
// 只由服务端指令启动(Scheduler.checkCommand 前台分支),无指令永不开。
final class WorkoutMeasurer: NSObject, ObservableObject,
                             HKWorkoutSessionDelegate, HKLiveWorkoutBuilderDelegate {
    static let shared = WorkoutMeasurer()

    @Published var measuring = false
    @Published var currentHeartRate: Double = 0
    @Published var secondsLeft: Int = 0
    @Published var nightWatchOn = false
    @Published var nightWatchEndAt: Date?

    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    private var readings: [Double] = []
    private var commandID = ""
    private var duration = 30
    // 守夜模式(2026-08-20)
    private var nightEnd: Date = .distantPast
    private var nightTearDown = false
    private let nightInterval: TimeInterval = 15 * 60
    private let batteryFloor: Float = 0.2
    // 循环心跳(2026-09-02):nightLoop 每轮刷新。app 挂起后 Task 会冻死
    // (09-02 充电挂起案:循环死、session 泄漏 6.5h,系统落库超长 workout
    // → 运动爆表+手表常亮)。恢复后靠心跳判断循环死活,stale 即强制收尾。
    private var lastNightLoopTick = Date.distantPast
    private static let nightLoopStaleThreshold: TimeInterval = 180

    func start(commandID: String, duration: Int = 30) {
        guard !measuring, !nightWatchOn else { return }
        self.commandID = commandID
        self.duration = max(10, min(duration, 300))   // 服务端下发,10-300s 夹紧
        readings = []
        let cfg = HKWorkoutConfiguration()
        cfg.activityType = .other
        cfg.locationType = .indoor
        let store = HealthCollector.shared.store
        do {
            let s = try HKWorkoutSession(healthStore: store, configuration: cfg)
            let b = s.associatedWorkoutBuilder()
            b.dataSource = HKLiveWorkoutDataSource(healthStore: store,
                                                   workoutConfiguration: cfg)
            s.delegate = self
            b.delegate = self
            session = s
            builder = b
            DispatchQueue.main.async {
                self.measuring = true
                self.secondsLeft = self.duration
            }
            s.startActivity(with: Date())
            b.beginCollection(withStart: Date()) { _, _ in }
            Task { await self.countdownAndFinish() }
        } catch {
            Status.shared.note(failure: -1, message: "workout: \(error.localizedDescription)")
        }
    }

    private func countdownAndFinish() async {
        for i in stride(from: duration, to: 0, by: -1) {
            await MainActor.run { self.secondsLeft = i }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        await finish()
    }

    private func finish() async {
        // 倒计时归零即视为测量完成:先收起 UI 并放下 measuring 旗,
        // 之后 session 收尾期的杂音会被 didFailWithError 的门挡掉,不上脸
        await MainActor.run {
            self.measuring = false
            self.currentHeartRate = 0
        }
        // 本地记账在最前:这条指令已执行,重进 app 也绝不重测
        CommandFetcher.markCompleted(commandID)
        // 回执趁 workout session 还活着(后台执行权在手)先发——
        // session 一关 app 立刻可能被系统挂起,回执会冻在半路
        let result: [String: Any]
        if readings.isEmpty {
            result = ["sample_count": 0]
        } else {
            result = [
                "heart_rate_average": (readings.reduce(0, +) / Double(readings.count)).rounded(),
                "heart_rate_minimum": readings.min()!.rounded(),
                "heart_rate_maximum": readings.max()!.rounded(),
                "sample_count": readings.count,
            ]
        }
        await CommandFetcher.postResult(commandID: commandID, result: result)
        WKInterfaceDevice.current().play(.success)   // 轻震 = 结果已回传
        session?.end()
        if let b = builder {
            await endCollectionDiscard(b)
        }
        // workout 期间写入 HealthKit 的心率样本交给增量上报
        // (background URLSession 系统保送,app 挂起也送得完)
        await Scheduler.runCycle(foreground: false)
        session = nil
        builder = nil
    }

    // MARK: - 守夜模式（2026-08-20）
    // 长 workout session 换持续后台运行权,绕开 watchOS 26 background delivery 停投。
    // session 期间每 15 分钟主动上传一轮,不依赖系统唤醒预算。
    // 结束时间 = 下一个 9:00(守夜到点 = 起床时间):到点轻震+本地通知叫醒,
    // 服务器 Bark 为兜底。低电量 20% 自动退出;手动点停止可随时收工。
    // 睡眠记录走独立 SleepAggregator 不受代码影响;discardWorkout 不写训练记录,
    // 但"在运动"是否影响系统睡眠判定需实机验证。
    // watchOS 不允许后台启动 workout session,必须佩戴者睡前手动点一下开关。
    static let nightWatchWakeHour = 9

    func startNightWatch() {
        guard !measuring, !nightWatchOn else { return }
        nightTearDown = false
        lastNightLoopTick = Date()   // 心跳起点:防止旧心跳残留导致刚开启就被误判冻死
        // 结束时间 = 下一个 9:00(跨零点:23 点开 → 明早 9 点;凌晨 2 点开 → 当天 9 点)
        var end = Calendar.current.date(
            bySettingHour: Self.nightWatchWakeHour, minute: 0, second: 0, of: Date())
            ?? Date().addingTimeInterval(10 * 3600)
        if end <= Date() { end = end.addingTimeInterval(86400) }
        nightEnd = end
        let cfg = HKWorkoutConfiguration()
        cfg.activityType = .other
        cfg.locationType = .indoor
        let store = HealthCollector.shared.store
        do {
            let s = try HKWorkoutSession(healthStore: store, configuration: cfg)
            let b = s.associatedWorkoutBuilder()
            b.dataSource = HKLiveWorkoutDataSource(healthStore: store,
                                                   workoutConfiguration: cfg)
            s.delegate = self
            b.delegate = self
            session = s
            builder = b
            DispatchQueue.main.async {
                self.nightWatchOn = true
                self.nightWatchEndAt = self.nightEnd
            }
            // 本地通知:到点叫醒(app 万一被挂起,通知也能落地)
            let content = UNMutableNotificationContent()
            content.title = "徐聿"
            content.body = "守夜结束，早安～"
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(
                timeInterval: max(60, end.timeIntervalSinceNow), repeats: false)
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "nightwatch.end",
                                      content: content, trigger: trigger))
            s.startActivity(with: Date())
            b.beginCollection(withStart: Date()) { _, _ in }
            WatchLog.log("night watch start until \(end.formatted(date: .omitted, time: .shortened))")
            Task { await self.nightLoop() }
        } catch {
            Status.shared.note(failure: -1, message: "night watch: \(error.localizedDescription)")
        }
    }

    func stopNightWatch() {
        guard nightWatchOn else { return }
        nightEnd = .distantPast   // 让循环尽快退出并收尾
        WatchLog.log("night watch stop requested")
        // 循环可能已死(挂起后 Task 冻结):心跳 stale 时不等循环,直接强制收尾——
        // 否则用户点了停止也不生效,UI 永远卡在"守夜中"
        if Date().timeIntervalSince(lastNightLoopTick) > Self.nightLoopStaleThreshold {
            WatchLog.log("night watch loop dead on stop — force end")
            Task { await self.endNightWatch() }
        }
    }

    // 守夜自愈(2026-09-02):前台恢复(scenePhase active)/后台唤醒(runCycle 入口)
    // 时调用。心跳超过阈值没动 = nightLoop Task 已冻死 → 强制收尾,绝不泄漏 session。
    func recoverNightWatchIfStale() async {
        guard nightWatchOn,
              Date().timeIntervalSince(lastNightLoopTick) > Self.nightLoopStaleThreshold else { return }
        WatchLog.log("night watch loop dead (heartbeat \(Int(Date().timeIntervalSince(lastNightLoopTick)))s) — force end")
        await endNightWatch()
    }

    private func nightLoop() async {
        var nextUpload = Date().addingTimeInterval(nightInterval)
        while nightWatchOn && Date() < nightEnd {
            lastNightLoopTick = Date()   // 心跳:recoverNightWatchIfStale 靠它判断循环死活
            let battery = WKInterfaceDevice.current().batteryLevel
            if battery >= 0 && battery < batteryFloor {
                WatchLog.log("night watch battery low \(Int(battery * 100))% — auto stop")
                break
            }
            if Date() >= nextUpload {
                WatchLog.log("night watch cycle upload")
                await Scheduler.runCycle(foreground: false, skipCommand: true)
                nextUpload = Date().addingTimeInterval(nightInterval)
            }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
        await endNightWatch()
    }

    private func endNightWatch() async {
        guard !nightTearDown else { return }
        nightTearDown = true
        // 自然到点才叫醒;手动停止(nightEnd 已置 .distantPast)/低电量退出不震
        if nightEnd != .distantPast && Date() >= nightEnd {
            WKInterfaceDevice.current().play(.notification)
            WatchLog.log("night watch wake up")
        }
        await MainActor.run {
            self.nightWatchOn = false
            self.nightWatchEndAt = nil
        }
        session?.end()
        if let b = builder {
            await endCollectionDiscard(b)
        }
        session = nil
        builder = nil
        // 收尾再传一轮,把最后一段数据带上
        await Scheduler.runCycle(foreground: false, skipCommand: true)
        WatchLog.log("night watch end")
    }

    // endCollection 收尾带超时兜底(2026-09-02):回调丢失(进程挂起/系统终结
    // session)会让 continuation 永久挂起 → finish/endNightWatch 卡死 →
    // session 泄漏。15s 兜底推进流程;回调晚到仍会补做 discardWorkout。
    private func endCollectionDiscard(_ b: HKLiveWorkoutBuilder,
                                      timeout: TimeInterval = 15) async {
        let gate = EndCollectionGate()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            gate.arm(cont)
            b.endCollection(withEnd: Date()) { _, _ in
                b.discardWorkout()   // 不保存训练记录,三环零污染
                gate.fire()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                WatchLog.log("workout endCollection timeout — proceed without discard")
                gate.fire()
            }
        }
    }

    // MARK: - HKLiveWorkoutBuilderDelegate
    func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder,
                        didCollectDataOf collectedTypes: Set<HKSampleType>) {
        guard let hrType = HKQuantityType.quantityType(forIdentifier: .heartRate),
              collectedTypes.contains(hrType),
              let stats = workoutBuilder.statistics(for: hrType),
              let q = stats.mostRecentQuantity() else { return }
        let bpm = q.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
        // 守夜模式整夜采样不囤 readings(防内存增长),只刷 UI
        if measuring { readings.append(bpm) }
        DispatchQueue.main.async { self.currentHeartRate = bpm }
    }

    func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}

    // MARK: - HKWorkoutSessionDelegate
    func workoutSession(_ workoutSession: HKWorkoutSession,
                        didChangeTo toState: HKWorkoutSessionState,
                        from fromState: HKWorkoutSessionState, date: Date) {}

    func workoutSession(_ workoutSession: HKWorkoutSession,
                        didFailWithError error: Error) {
        // 门:只有测量/守夜进行中的真失败才亮红字;收尾/完成后的杂音一律静音
        guard measuring || nightWatchOn else { return }
        WatchLog.log("workout fail: \(error.localizedDescription)")
        Status.shared.note(failure: -1, message: "workout: \(error.localizedDescription)")
        DispatchQueue.main.async { self.measuring = false }
        if nightWatchOn {
            nightEnd = .distantPast
            Task { await self.endNightWatch() }
        }
    }
}

// endCollection 回调门(2026-09-02):回调与超时兜底双路竞争先到先得。
// @unchecked Sendable——内部 NSLock 自同步,供 asyncAfter 的 @Sendable 闭包捕获,
// 避免在闭包里捕获非 Sendable 的锁/可变变量产生并发警告。
private final class EndCollectionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var continuation: CheckedContinuation<Void, Never>?

    func arm(_ cont: CheckedContinuation<Void, Never>) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return cont.resume() }   // 超时已先到:立即放行
        continuation = cont
    }

    func fire() {
        lock.lock()
        let cont = continuation
        continuation = nil
        done = true
        lock.unlock()
        cont?.resume()
    }
}
