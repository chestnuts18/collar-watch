import Foundation
import HealthKit
import SwiftUI
import WatchKit
import WidgetKit

// 实时运动陪练模式（2026-12-24 新增）：
// 由「徐聿健康」自己主持 HKWorkoutSession + HKLiveWorkoutBuilder，
// 系统不冻结后台，每 30 秒把实时心率 / 消耗 / 时长直推服务器；
// 结束时 finishWorkout() 正常写入 Apple 健康并闭环健身三环。
final class LiveWorkoutManager: NSObject, ObservableObject,
                                HKWorkoutSessionDelegate, HKLiveWorkoutBuilderDelegate,
                                @unchecked Sendable {
    static let shared = LiveWorkoutManager()

    enum WorkoutPreset: String, CaseIterable, Identifiable {
        case running
        case walking
        case hiit
        case strength
        case elliptical
        case yoga
        case other

        var id: String { rawValue }

        var title: String {
            switch self {
            case .running: return "跑步"
            case .walking: return "健走"
            case .hiit: return "有氧跳操"
            case .strength: return "力量训练"
            case .elliptical: return "椭圆机"
            case .yoga: return "瑜伽拉伸"
            case .other: return "其他运动"
            }
        }

        var icon: String {
            switch self {
            case .running: return "figure.run"
            case .walking: return "figure.walk"
            case .hiit: return "flame.fill"
            case .strength: return "dumbbell.fill"
            case .elliptical: return "figure.elliptical"
            case .yoga: return "figure.mind.and.body"
            case .other: return "bolt.heart.fill"
            }
        }

        var activityType: HKWorkoutActivityType {
            switch self {
            case .running: return .running
            case .walking: return .walking
            case .hiit: return .highIntensityIntervalTraining
            case .strength: return .traditionalStrengthTraining
            case .elliptical: return .elliptical
            case .yoga: return .yoga
            case .other: return .other
            }
        }

        static func from(activityType: HKWorkoutActivityType) -> WorkoutPreset {
            switch activityType {
            case .running: return .running
            case .walking: return .walking
            case .highIntensityIntervalTraining: return .hiit
            case .traditionalStrengthTraining, .functionalStrengthTraining: return .strength
            case .elliptical: return .elliptical
            case .yoga: return .yoga
            default: return .other
            }
        }
    }

    @Published var isActive = false
    @Published var isPaused = false
    @Published var ending = false
    @Published var currentPreset: WorkoutPreset = .other
    @Published var currentHeartRate: Double = 0
    @Published var activeEnergyKcal: Double = 0
    @Published var distanceMeters: Double = 0
    @Published var elapsedSeconds: Int = 0
    @Published var lastSyncAt: Date?
    @Published var syncError: String?

    private let stateLock = NSLock()
    private var _activeFlag = false
    private var _pausedFlag = false
    private var _endingFlag = false
    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    private var startedAt = Date()
    private var latestHR: Double = 0
    private var avgHR: Double = 0
    private var maxHR: Double = 0
    private var latestKcal: Double = 0
    private var latestDistM: Double = 0
    private var hrReadings: [Double] = []
    private var lastStreamPostAt = Date.distantPast
    private var tickerTask: Task<Void, Never>?
    private var streamTask: Task<Void, Never>?

    var heartRateZone: (label: String, color: Color, progress: Double) {
        let hr = currentHeartRate
        if hr <= 0 {
            return ("心率准备中", .secondary, 0.08)
        }
        if hr < 110 {
            return ("热身", .blue, max(0.15, min(0.35, (hr - 60) / 50 * 0.25 + 0.1)))
        }
        if hr < 135 {
            return ("燃脂", .green, 0.35 + (hr - 110) / 25 * 0.25)
        }
        if hr < 155 {
            return ("有氧", .orange, 0.60 + (hr - 135) / 20 * 0.22)
        }
        return ("冲刺", .red, min(1.0, 0.82 + (hr - 155) / 30 * 0.18))
    }

    var activeSnapshot: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _activeFlag
    }

    func start(preset: WorkoutPreset) {
        guard !WorkoutMeasurer.shared.measuring else {
            WatchLog.log("live workout blocked: measurer active")
            return
        }
        stateLock.lock()
        guard !_activeFlag else {
            stateLock.unlock()
            return
        }
        _activeFlag = true
        _pausedFlag = false
        _endingFlag = false
        startedAt = Date()
        latestHR = 0
        avgHR = 0
        maxHR = 0
        latestKcal = 0
        latestDistM = 0
        hrReadings = []
        lastStreamPostAt = .distantPast
        stateLock.unlock()

        let cfg = HKWorkoutConfiguration()
        cfg.activityType = preset.activityType
        cfg.locationType = .indoor
        let store = HealthCollector.shared.store

        do {
            let s = try HKWorkoutSession(healthStore: store, configuration: cfg)
            let b = s.associatedWorkoutBuilder()
            b.dataSource = HKLiveWorkoutDataSource(healthStore: store, workoutConfiguration: cfg)
            s.delegate = self
            b.delegate = self
            stateLock.lock()
            session = s
            builder = b
            stateLock.unlock()

            let now = Date()
            s.startActivity(with: now)
            b.beginCollection(withStart: now) { ok, err in
                if !ok, let err {
                    WatchLog.log("live beginCollection err: \(err.localizedDescription)")
                }
            }
            WatchLog.log("live workout start preset=\(preset.rawValue)")

            DispatchQueue.main.async {
                self.currentPreset = preset
                self.isActive = true
                self.isPaused = false
                self.ending = false
                self.currentHeartRate = 0
                self.activeEnergyKcal = 0
                self.distanceMeters = 0
                self.elapsedSeconds = 0
                self.lastSyncAt = nil
                self.syncError = nil
            }
            WKInterfaceDevice.current().play(.start)
            startLoops(preset: preset)
            Task {
                _ = await self.postAction("start", preset: preset)
            }
            WidgetCenter.shared.reloadTimelines(ofKind: "CollarComplication")
        } catch {
            stateLock.lock()
            _activeFlag = false
            session = nil
            builder = nil
            stateLock.unlock()
            WatchLog.log("live workout start fail: \(error.localizedDescription)")
            DispatchQueue.main.async {
                self.syncError = error.localizedDescription
            }
        }
    }

    func togglePause() {
        stateLock.lock()
        guard _activeFlag, !_endingFlag, let s = session else {
            stateLock.unlock()
            return
        }
        let nextPause = !_pausedFlag
        _pausedFlag = nextPause
        stateLock.unlock()

        if nextPause {
            s.pause()
            WKInterfaceDevice.current().play(.stop)
        } else {
            s.resume()
            WKInterfaceDevice.current().play(.start)
        }
        DispatchQueue.main.async {
            self.isPaused = nextPause
        }
    }

    func end(save: Bool) async {
        stateLock.lock()
        guard _activeFlag, !_endingFlag else {
            stateLock.unlock()
            return
        }
        _endingFlag = true
        let s = session
        let b = builder
        let preset = currentPreset
        stateLock.unlock()

        await MainActor.run {
            self.ending = true
        }
        tickerTask?.cancel()
        streamTask?.cancel()
        tickerTask = nil
        streamTask = nil

        // 先趁 workout 会话特权还在，把最终统计发给服务器
        _ = await postAction("end", preset: preset, saved: save)

        s?.end()
        if let b {
            await endCollectionAndSave(b, save: save)
        }
        WKInterfaceDevice.current().play(.success)

        stateLock.lock()
        _activeFlag = false
        _pausedFlag = false
        _endingFlag = false
        session = nil
        builder = nil
        stateLock.unlock()

        await MainActor.run {
            self.isActive = false
            self.isPaused = false
            self.ending = false
            self.currentHeartRate = 0
            self.activeEnergyKcal = 0
            self.distanceMeters = 0
            self.elapsedSeconds = 0
        }

        WatchLog.log("live workout ended save=\(save)")
        WidgetCenter.shared.reloadTimelines(ofKind: "CollarComplication")
        // 结束后立刻补传一轮健康库增量样本
        await Scheduler.runCycle(foreground: false, force: true)
    }

    func recoverActiveWorkout() {
        let store = HealthCollector.shared.store
        store.recoverActiveWorkoutSession { [weak self] recovered, err in
            guard let self, let recovered else {
                if let err {
                    WatchLog.log("recover workout err: \(err.localizedDescription)")
                }
                return
            }
            let preset = WorkoutPreset.from(activityType: recovered.workoutConfiguration.activityType)
            let b = recovered.associatedWorkoutBuilder()
            self.stateLock.lock()
            guard !self._activeFlag else {
                self.stateLock.unlock()
                return
            }
            self._activeFlag = true
            self._pausedFlag = (recovered.state == .paused)
            self._endingFlag = false
            self.session = recovered
            self.builder = b
            self.startedAt = recovered.startDate ?? Date()
            self.stateLock.unlock()

            recovered.delegate = self
            b.delegate = self
            let pausedNow = (recovered.state == .paused)
            DispatchQueue.main.async {
                self.currentPreset = preset
                self.isActive = true
                self.isPaused = pausedNow
                self.ending = false
            }
            self.startLoops(preset: preset)
            WatchLog.log("live workout recovered preset=\(preset.rawValue)")
        }
    }

    func snapshotForMeasureCommand() -> [String: Any] {
        stateLock.lock()
        let arr = Array(hrReadings.suffix(30))
        let last = latestHR
        stateLock.unlock()
        if arr.isEmpty {
            if last > 0 {
                let v = last.rounded()
                return [
                    "heart_rate_average": v,
                    "heart_rate_minimum": v,
                    "heart_rate_maximum": v,
                    "sample_count": 1,
                ]
            }
            return ["sample_count": 0]
        }
        return [
            "heart_rate_average": (arr.reduce(0, +) / Double(arr.count)).rounded(),
            "heart_rate_minimum": arr.min()!.rounded(),
            "heart_rate_maximum": arr.max()!.rounded(),
            "sample_count": arr.count,
        ]
    }

    private func startLoops(preset: WorkoutPreset) {
        tickerTask?.cancel()
        streamTask?.cancel()

        tickerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let sec = self.currentElapsedSeconds()
                await MainActor.run {
                    self.elapsedSeconds = sec
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }

        streamTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled, let self else { break }
                self.stateLock.lock()
                let active = self._activeFlag && !self._endingFlag
                let paused = self._pausedFlag
                self.stateLock.unlock()
                if active && !paused {
                    _ = await self.postAction("update", preset: preset)
                }
            }
        }
    }

    private func currentElapsedSeconds() -> Int {
        stateLock.lock()
        let b = builder
        let st = startedAt
        stateLock.unlock()
        if let b {
            return max(0, Int(b.elapsedTime))
        }
        return max(0, Int(Date().timeIntervalSince(st)))
    }

    private func postAction(_ action: String, preset: WorkoutPreset, saved: Bool = true) async -> Bool {
        stateLock.lock()
        let hr = latestHR
        let avg = avgHR
        let mx = maxHR
        let kcal = latestKcal
        let dist = latestDistM
        let st = startedAt
        lastStreamPostAt = Date()
        stateLock.unlock()

        let dur = currentElapsedSeconds()
        var body: [String: Any] = [
            "action": action,
            "source": "collar_live",
            "workout_type": preset.rawValue,
            "workout_label": preset.title,
            "started_at": st.timeIntervalSince1970,
            "duration_sec": dur,
            "active_energy_kcal": (kcal * 10).rounded() / 10,
            "distance_m": dist.rounded(),
        ]
        if hr > 0 { body["heart_rate"] = hr.rounded() }
        if avg > 0 { body["avg_heart_rate"] = avg.rounded() }
        if mx > 0 { body["max_heart_rate"] = mx.rounded() }
        if action == "end" { body["saved"] = saved }

        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return false }

        let original = Config.endpoint
        if await sendWorkoutPost(base: original, data: data, timeout: 6) {
            EndpointSelector.shared.noteSuccess()
            DispatchQueue.main.async {
                self.lastSyncAt = Date()
                self.syncError = nil
            }
            return true
        }
        let switched = await EndpointSelector.shared.noteFailure()
        if switched != original, await sendWorkoutPost(base: switched, data: data, timeout: 6) {
            DispatchQueue.main.async {
                self.lastSyncAt = Date()
                self.syncError = nil
            }
            return true
        }
        DispatchQueue.main.async {
            self.syncError = "直播同步重试中"
        }
        return false
    }

    private func sendWorkoutPost(base: URL, data: Data, timeout: TimeInterval) async -> Bool {
        let url = base.deletingLastPathComponent().appendingPathComponent("workout-state")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Config.token, forHTTPHeaderField: "X-Health-Token")
        req.timeoutInterval = timeout
        req.httpBody = data
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            return (resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
        } catch {
            return false
        }
    }

    private func endCollectionAndSave(_ b: HKLiveWorkoutBuilder, save: Bool, timeout: TimeInterval = 15) async {
        let gate = LiveWorkoutGate()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            gate.arm(cont)
            let timeoutItem = DispatchWorkItem {
                if gate.fire() {
                    WatchLog.log("live endCollection timeout")
                }
            }
            b.endCollection(withEnd: Date()) { _, _ in
                if save {
                    b.finishWorkout { _, err in
                        timeoutItem.cancel()
                        if let err {
                            WatchLog.log("live finishWorkout err: \(err.localizedDescription)")
                        }
                        _ = gate.fire()
                    }
                } else {
                    timeoutItem.cancel()
                    b.discardWorkout()
                    _ = gate.fire()
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutItem)
        }
    }

    // MARK: - HKLiveWorkoutBuilderDelegate
    func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder,
                        didCollectDataOf collectedTypes: Set<HKSampleType>) {
        var newHR: Double?
        var newAvgHR: Double?
        var newMaxHR: Double?
        var newKcal: Double?
        var newDist: Double?

        if let hrType = HKQuantityType.quantityType(forIdentifier: .heartRate),
           collectedTypes.contains(hrType),
           let stats = workoutBuilder.statistics(for: hrType) {
            let unit = HKUnit.count().unitDivided(by: .minute())
            if let q = stats.mostRecentQuantity() { newHR = q.doubleValue(for: unit) }
            if let q = stats.averageQuantity() { newAvgHR = q.doubleValue(for: unit) }
            if let q = stats.maximumQuantity() { newMaxHR = q.doubleValue(for: unit) }
        }
        if let eType = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned),
           collectedTypes.contains(eType),
           let q = workoutBuilder.statistics(for: eType)?.sumQuantity() {
            newKcal = q.doubleValue(for: .kilocalorie())
        }
        if let dType = HKQuantityType.quantityType(forIdentifier: .distanceWalkingRunning),
           collectedTypes.contains(dType),
           let q = workoutBuilder.statistics(for: dType)?.sumQuantity() {
            newDist = q.doubleValue(for: .meter())
        }

        stateLock.lock()
        if let newHR {
            latestHR = newHR
            hrReadings.append(newHR)
            if hrReadings.count > 120 {
                hrReadings.removeFirst(hrReadings.count - 120)
            }
        }
        if let newAvgHR { avgHR = newAvgHR }
        if let newMaxHR { maxHR = newMaxHR }
        if let newKcal { latestKcal = newKcal }
        if let newDist { latestDistM = newDist }
        let shouldBackupStream = _activeFlag && !_pausedFlag && !_endingFlag
            && newHR != nil
            && Date().timeIntervalSince(lastStreamPostAt) >= 32
        let preset = currentPreset
        stateLock.unlock()

        DispatchQueue.main.async {
            if let newHR { self.currentHeartRate = newHR }
            if let newKcal { self.activeEnergyKcal = newKcal }
            if let newDist { self.distanceMeters = newDist }
        }

        if shouldBackupStream {
            Task { _ = await self.postAction("update", preset: preset) }
        }
    }

    func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}

    // MARK: - HKWorkoutSessionDelegate
    func workoutSession(_ workoutSession: HKWorkoutSession,
                        didChangeTo toState: HKWorkoutSessionState,
                        from fromState: HKWorkoutSessionState,
                        date: Date) {}

    func workoutSession(_ workoutSession: HKWorkoutSession,
                        didFailWithError error: Error) {
        WatchLog.log("live session err: \(error.localizedDescription)")
        DispatchQueue.main.async {
            self.syncError = error.localizedDescription
        }
    }
}

private final class LiveWorkoutGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var continuation: CheckedContinuation<Void, Never>?

    func arm(_ cont: CheckedContinuation<Void, Never>) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return cont.resume() }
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
