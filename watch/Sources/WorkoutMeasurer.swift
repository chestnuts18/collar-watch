import Foundation
import HealthKit
import WatchKit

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
    @Published var lastManualSummary: String?

    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    private var readings: [Double] = []
    private var commandID = ""
    private var duration = 30
    private var summaryClearTask: Task<Void, Never>?
    private var countdownTask: Task<Void, Never>?
    private let stateLock = NSLock()
    private var isEnding = false

    private func tryBeginEnding() -> (Bool, HKWorkoutSession?, HKLiveWorkoutBuilder?) {
        stateLock.lock(); defer { stateLock.unlock() }
        guard !isEnding else { return (false, nil, nil) }
        isEnding = true
        let s = session
        let b = builder
        session = nil
        builder = nil
        return (true, s, b)
    }

    private func finishEnding() {
        stateLock.lock(); defer { stateLock.unlock() }
        isEnding = false
    }

    private func prepareStart() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        guard !isEnding else { return false }
        return true
    }

    func startManual(duration: Int = 30) {
        let manualID = "manual_\(Int(Date().timeIntervalSince1970))"
        start(commandID: manualID, duration: duration)
    }

    func start(commandID: String, duration: Int = 30) {
        guard !measuring, prepareStart() else { return }
        countdownTask?.cancel()
        countdownTask = nil
        self.commandID = commandID
        self.duration = max(10, min(duration, 300))   // 服务端下发,10-300s 夹紧
        readings = []
        WatchLog.log("measure start id=\(commandID) dur=\(self.duration)s")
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
            countdownTask = Task { await self.countdownAndFinish() }
        } catch {
            Status.shared.note(failure: -1, message: "workout: \(error.localizedDescription)")
        }
    }

    func cancel() async {
        countdownTask?.cancel()
        countdownTask = nil
        let (entered, s, b) = tryBeginEnding()
        await MainActor.run {
            self.measuring = false
            self.currentHeartRate = 0
            self.secondsLeft = 0
        }
        guard entered else { return }
        s?.end()
        if let b {
            await endCollectionDiscard(b, timeout: 3)
        }
        finishEnding()
        await MainActor.run {
            WKInterfaceDevice.current().play(.stop)
        }
        WatchLog.log("measure cancelled")
    }

    private func countdownAndFinish() async {
        for i in stride(from: duration, to: 0, by: -1) {
            guard !Task.isCancelled else { return }
            await MainActor.run { self.secondsLeft = i }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        guard !Task.isCancelled else { return }
        await finish()
    }

    private func finish() async {
        let (entered, s, b) = tryBeginEnding()
        guard entered else { return }
        // 倒计时归零即视为测量完成:先收起 UI 并放下 measuring 旗,
        // 之后 session 收尾期的杂音会被 didFailWithError 的门挡掉,不上脸
        await MainActor.run {
            self.measuring = false
            self.currentHeartRate = 0
        }
        let isManual = commandID.hasPrefix("manual_")
        if !isManual {
            // 本地记账在最前:这条指令已执行,重进 app 也绝不重测
            CommandFetcher.markCompleted(commandID)
        }
        // 回执趁 workout session 还活着(后台执行权在手)先发——
        // session 一关 app 立刻可能被系统挂起,回执会冻在半路
        let result: [String: Any]
        if readings.isEmpty {
            result = ["sample_count": 0]
        } else {
            let avg = (readings.reduce(0, +) / Double(readings.count))
            let mn = readings.min()!
            let mx = readings.max()!
            result = [
                "heart_rate_average": avg.rounded(),
                "heart_rate_minimum": mn.rounded(),
                "heart_rate_maximum": mx.rounded(),
                "sample_count": readings.count,
            ]
            if isManual {
                let msg = "刚测完 · 均 \(Int(avg.rounded())) bpm"
                await MainActor.run {
                    self.summaryClearTask?.cancel()
                    self.lastManualSummary = msg
                    self.summaryClearTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 8_000_000_000)
                        guard !Task.isCancelled else { return }
                        self?.lastManualSummary = nil
                    }
                }
            }
        }
        if isManual {
            if !readings.isEmpty {
                let avg = readings.reduce(0, +) / Double(readings.count)
                await WatchSummaryClient.shared.reportManualMeasure(
                    avg: avg,
                    min: readings.min() ?? avg,
                    max: readings.max() ?? avg,
                    count: readings.count
                )
            }
        } else {
            await CommandFetcher.postResult(commandID: commandID, result: result)
        }
        await MainActor.run {
            WKInterfaceDevice.current().play(.success)   // 轻震 = 结果已回传
        }
        s?.end()
        if let b {
            await endCollectionDiscard(b)
        }
        finishEnding()
        // workout 期间写入 HealthKit 的心率样本交给增量上报
        // (background URLSession 系统保送,app 挂起也送得完),绕过冷却立刻送回
        await Scheduler.runCycle(foreground: false, force: true)
    }

    // endCollection 收尾带超时兜底(2026-09-02):回调丢失(进程挂起/系统终结
    // session)会让 continuation 永久挂起 → finish 卡死 →
    // session 泄漏。15s 兜底推进流程;回调晚到仍会补做 discardWorkout。
    private func endCollectionDiscard(_ b: HKLiveWorkoutBuilder,
                                      timeout: TimeInterval = 15) async {
        let gate = EndCollectionGate()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            gate.arm(cont)
            let timeoutItem = DispatchWorkItem {
                if gate.fire() {
                    WatchLog.log("workout endCollection timeout — proceed without discard")
                }
            }
            b.endCollection(withEnd: Date()) { _, _ in
                timeoutItem.cancel()
                b.discardWorkout()   // 不保存训练记录,三环零污染
                _ = gate.fire()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutItem)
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
        // 门:只有测量进行中的真失败才亮红字;收尾/完成后的杂音一律静音
        guard measuring else { return }
        WatchLog.log("workout fail: \(error.localizedDescription)")
        Status.shared.note(failure: -1, message: "workout: \(error.localizedDescription)")
        DispatchQueue.main.async {
            self.measuring = false
            self.currentHeartRate = 0
        }
        session = nil
        builder = nil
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

    @discardableResult
    func fire() -> Bool {
        lock.lock()
        guard !done else {
            lock.unlock()
            return false
        }
        let cont = continuation
        continuation = nil
        done = true
        lock.unlock()
        cont?.resume()
        return true
    }
}
