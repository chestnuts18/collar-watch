import Foundation
import HealthKit

// 一条待上报样本。extra 仅睡眠聚合用(分段汇总),数值类为 nil。
struct Sample {
    let type: String
    let value: Double?
    let unit: String
    let at: Date
    var extra: [String: Any]? = nil

    func asJSON(iso: ISO8601DateFormatter) -> [String: Any] {
        var d: [String: Any] = ["type": type, "unit": unit, "at": iso.string(from: at)]
        d["value"] = value ?? NSNull()
        if let extra { d["extra"] = extra }
        return d
    }
}

// 点测类增量采集。游标(anchor)只在上报成功后由 Uploader 回调提交——
// 失败不前进,样本反正躺在健康库里,下次重查自动重传,服务端 (type,at) 幂等。
final class HealthCollector {
    static let shared = HealthCollector()
    let store = HKHealthStore()

    // 数据全走手表(HAE 延迟太高、且要手机亮屏)。累计类一并采集。
    // 双计红线:关 HAE 前手表也推累计=翻倍;切换当天库里 HAE 残留会和手表叠加,
    // 明天起纯手表干净。距离用 mile 匹配 HAE 单位,免今日总量 sum 时单位混。
    private let quantityTypes: [(HKQuantityTypeIdentifier, String, HKUnit, String)] = [
        (.heartRate, "heart_rate", HKUnit(from: "count/min"), "count/min"),
        (.heartRateVariabilitySDNN, "heart_rate_variability", .secondUnit(with: .milli), "ms"),
        (.restingHeartRate, "resting_heart_rate", HKUnit(from: "count/min"), "count/min"),
        (.respiratoryRate, "respiratory_rate", HKUnit(from: "count/min"), "count/min"),
        // 血氧:HK 只有手动测量记录(血氧 app 测 30 秒),后台不能主动测。
        // 首次 anchor=nil 会全量补历史手动记录,之后增量。type 名用 spo2 对齐服务端。
        (.oxygenSaturation, "spo2", .percent(), "percent"),
        // 腕温:SE3 睡眠期采集,每晚一两条。命名与 HAE 同款,两源自动合流。
        (.appleSleepingWristTemperature, "apple_sleeping_wrist_temperature", .degreeCelsius(), "degC"),
        // 累计类(今日总量=服务端 sum 当天样本)。只有手表账,不戴表时段会缺。
        (.stepCount, "step_count", .count(), "count"),
        (.distanceWalkingRunning, "walking_running_distance", .mile(), "mi"),
        (.flightsClimbed, "flights_climbed", .count(), "count"),
        (.activeEnergyBurned, "active_energy_burned", .kilocalorie(), "kcal"),
        (.appleExerciseTime, "apple_exercise_time", .minute(), "min"),
    ]

    var deliverySampleTypes: [HKSampleType] {
        var t: [HKSampleType] = quantityTypes.compactMap {
            HKObjectType.quantityType(forIdentifier: $0.0) as HKSampleType?
        }
        t.append(HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!)
        return t
    }

    var readTypes: Set<HKObjectType> {
        var set = Set(deliverySampleTypes.map { $0 as HKObjectType })
        if #available(watchOS 11.0, *) {
            set.insert(HKObjectType.stateOfMindType())
        }
        return set
    }

    var shareTypes: Set<HKSampleType> {
        var share: Set<HKSampleType> = [HKObjectType.workoutType()]
        let shareIds: [HKQuantityTypeIdentifier] = [
            .activeEnergyBurned,
            .heartRate,
            .distanceWalkingRunning,
        ]
        for id in shareIds {
            if let t = HKObjectType.quantityType(forIdentifier: id) {
                share.insert(t)
            }
        }
        if #available(watchOS 11.0, *) {
            share.insert(HKObjectType.stateOfMindType())
        }
        return share
    }

    func requestAuthorization() async throws {
        // workout + 活动能量/心率/距离写权限：供实时运动模式写入苹果健康并闭环三环
        try await store.requestAuthorization(toShare: shareTypes, read: readTypes)
    }

    func isAuthorizationSatisfied() async -> Bool {
        guard let reqStatus = try? await store.statusForAuthorizationRequest(
            toShare: shareTypes,
            read: readTypes
        ) else {
            return false
        }
        return reqStatus == .unnecessary
    }

    func saveStateOfMind(tag: String) async {
        guard #available(watchOS 11.0, *) else { return }
        let spec: (Double, [HKStateOfMind.Label])?
        switch tag {
        case "happy":
            spec = (0.85, [.happy])
        case "miss_you":
            spec = (0.45, [.passionate])
        case "irritable":
            spec = (-0.65, [.annoyed, .frustrated])
        case "angry":
            spec = (-0.80, [.angry])
        case "aggrieved":
            spec = (-0.75, [.sad, .discouraged])
        case "calm":
            spec = (0.35, [.calm, .peaceful])
        default:
            spec = nil
        }
        guard let (valence, labels) = spec else { return }
        let sample = HKStateOfMind(
            date: Date(),
            kind: .momentaryEmotion,
            valence: valence,
            labels: labels,
            associations: []
        )
        try? await store.save(sample)
    }

    /// 快速查询最新 1 条心率样本，供后台投递判断当前是否处于高心率运动态
    func fetchLatestHeartRate(timeout: TimeInterval = 2.5) async -> (bpm: Double, at: Date)? {
        guard let hrType = HKObjectType.quantityType(forIdentifier: .heartRate) else { return nil }
        return await withCheckedContinuation { cont in
            let state = LatestHRQueryState(cont)
            let timeoutItem = DispatchWorkItem {
                _ = state.finish(nil)
            }
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
            let q = HKSampleQuery(
                sampleType: hrType,
                predicate: nil,
                limit: 1,
                sortDescriptors: [sort]
            ) { _, rows, _ in
                timeoutItem.cancel()
                guard let qs = rows?.first as? HKQuantitySample else {
                    _ = state.finish(nil)
                    return
                }
                let bpm = qs.quantity.doubleValue(for: HKUnit(from: "count/min"))
                _ = state.finish((bpm, qs.endDate))
            }
            store.execute(q)
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutItem)
        }
    }

    // 返回 (新样本, 待提交游标)。游标编码后交 Uploader,200 后 commit。
    // 10 类并行查询(2026-08-19):串行叠加是后台窗口杀手,并行=最慢单查询耗时。
    func collect() async -> (samples: [Sample], pendingAnchors: [String: Data]) {
        var samples: [Sample] = []
        var anchors: [String: Data] = [:]
        await withTaskGroup(of: (String, [Sample], HKQueryAnchor?)?.self) { group in
            for (id, name, unit, unitLabel) in quantityTypes {
                guard let qt = HKObjectType.quantityType(forIdentifier: id) else { continue }
                group.addTask {
                    guard let (rows, newAnchor) = try? await self.queryAnchored(type: qt) else {
                        return (name, [], nil)
                    }
                    var out: [Sample] = []
                    for s in rows {
                        guard let qs = s as? HKQuantitySample else { continue }
                        out.append(Sample(type: name, value: qs.quantity.doubleValue(for: unit),
                                          unit: unitLabel, at: qs.endDate))
                    }
                    return (name, out, newAnchor)
                }
            }
            if #available(watchOS 11.0, *) {
                let somType = HKObjectType.stateOfMindType()
                group.addTask {
                    guard let (rows, newAnchor) = try? await self.queryAnchored(type: somType) else {
                        return ("state_of_mind", [], nil)
                    }
                    var out: [Sample] = []
                    for s in rows {
                        guard let som = s as? HKStateOfMind else { continue }
                        let val = (som.valence * 1000.0).rounded() / 1000.0
                        let extra: [String: Any] = [
                            "kind": som.kind == .dailyMood ? "daily" : "momentary",
                            "labels": som.labels.map { String(describing: $0) },
                            "associations": som.associations.map { String(describing: $0) },
                        ]
                        out.append(Sample(type: "state_of_mind", value: val, unit: "valence", at: som.endDate, extra: extra))
                    }
                    return ("state_of_mind", out, newAnchor)
                }
            }
            for await r in group {
                guard let r else { continue }
                samples.append(contentsOf: r.1)
                if let newAnchor = r.2,
                   let data = try? NSKeyedArchiver.archivedData(withRootObject: newAnchor,
                                                                requiringSecureCoding: true) {
                    anchors[r.0] = data
                }
            }
        }
        return (samples, anchors)
    }

    static func commit(anchors: [String: Data]) {
        let ud = UserDefaults.standard
        for (name, data) in anchors { ud.set(data, forKey: "anchor.\(name)") }
    }

    private func savedAnchor(for name: String) -> HKQueryAnchor? {
        guard let data = UserDefaults.standard.data(forKey: "anchor.\(name)") else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
    }

    private func queryAnchored(type: HKSampleType) async throws -> ([HKSample], HKQueryAnchor?) {
        let name = shortName(for: type)
        let t0 = Date()
        return try await withCheckedThrowingContinuation { cont in
            let state = AnchoredQueryState(cont)
            let timeoutItem = DispatchWorkItem {
                if state.finish(.failure(CancellationError())) {
                    WatchLog.log("hk query \(name) timeout, forced finish")
                }
            }
            let q = HKAnchoredObjectQuery(type: type, predicate: nil,
                                          anchor: savedAnchor(for: name),
                                          limit: HKObjectQueryNoLimit) { _, rows, _, newAnchor, _ in
                timeoutItem.cancel()
                if state.finish(.success((rows ?? [], newAnchor))) {
                    WatchLog.log("hk query \(name) done \(Int(Date().timeIntervalSince(t0) * 1000))ms")
                }
            }
            store.execute(q)
            // 兜底(2026-08-20; 2026-12-21 加锁+可取消):7s 强制收尾，正常完成即取消不再误打超时日志
            DispatchQueue.global().asyncAfter(deadline: .now() + 7, execute: timeoutItem)
        }
    }

    private func shortName(for type: HKSampleType) -> String {
        if #available(watchOS 11.0, *), type == HKObjectType.stateOfMindType() {
            return "state_of_mind"
        }
        for (id, name, _, _) in quantityTypes
        where HKObjectType.quantityType(forIdentifier: id) == type { return name }
        return type.identifier
    }
}

private final class AnchoredQueryState: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private let cont: CheckedContinuation<([HKSample], HKQueryAnchor?), Error>

    init(_ cont: CheckedContinuation<([HKSample], HKQueryAnchor?), Error>) {
        self.cont = cont
    }

    func finish(_ result: Result<([HKSample], HKQueryAnchor?), Error>) -> Bool {
        lock.lock()
        guard !resumed else { lock.unlock(); return false }
        resumed = true
        lock.unlock()
        cont.resume(with: result)
        return true
    }
}

private final class LatestHRQueryState: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private let cont: CheckedContinuation<(bpm: Double, at: Date)?, Never>

    init(_ cont: CheckedContinuation<(bpm: Double, at: Date)?, Never>) {
        self.cont = cont
    }

    func finish(_ value: (bpm: Double, at: Date)?) -> Bool {
        lock.lock()
        guard !resumed else { lock.unlock(); return false }
        resumed = true
        lock.unlock()
        cont.resume(returning: value)
        return true
    }
}
