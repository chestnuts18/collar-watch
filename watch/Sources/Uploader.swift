import Foundation
import WatchKit
import WidgetKit

// 上报器。watchOS 后台任务的 CPU 窗口只有几秒,上传必须交给系统的
// background URLSession:任务发起后 app 即可挂起,传输完成时系统用
// WKURLSessionRefreshBackgroundTask 重新拉起 app,由 delegate 收尾。
// 游标协议:发送前持久化待提交游标,HTTP 2xx 才 commit;失败直接丢批,
// 样本躺在健康库里下次重查重传,服务端 (type,at) 幂等兜底。
final class Uploader: NSObject, URLSessionDataDelegate {
    static let shared = Uploader()
    static let sessionID = "com.example.collarwatch.upload"
    private static let pendingKey = "pendingAnchors"
    private static let pendingSleepSigsKey = "pendingSleepSigs"
    private static let pendingLogSeqKey = "pendingLogSeq"
    private static let lastBatteryKey = "uploader.lastReportedBattery"
    private static let lastBatteryStateKey = "uploader.lastReportedBatteryState"
    private static let lastBatteryPingAtKey = "uploader.lastBatteryPingAt"
    private let stateLock = NSLock()
    private var pendingBattery: (Double, String)?
    private var pendingSampleCount: Int = 0

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        cfg.timeoutIntervalForResource = 120
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    // WKURLSessionRefreshBackgroundTask 的收尾闭包,didComplete 后调用
    var pendingSessionTask: (() -> Void)?

    private func batteryStateString() -> String {
        switch WKInterfaceDevice.current().batteryState {
        case .unplugged: return "unplugged"
        case .charging: return "charging"
        case .full: return "full"
        case .unknown: return "unknown"
        @unknown default: return "unknown"
        }
    }

    private func shouldSendBatteryHeartbeat(battery: Double, state: String) -> Bool {
        guard battery >= 0 else { return false }
        guard state == "charging" || state == "full" || battery >= 0.99 else { return false }
        let ud = UserDefaults.standard
        let prevState = ud.string(forKey: Self.lastBatteryStateKey) ?? ""
        let prevBat = ud.object(forKey: Self.lastBatteryKey) as? Double ?? -1
        let lastPing = ud.object(forKey: Self.lastBatteryPingAtKey) as? Date ?? .distantPast
        if state != prevState { return true }
        if prevBat < 0 || abs(battery - prevBat) >= 0.05 { return true }
        let minInterval: TimeInterval = (state == "full" || battery >= 0.99) ? 60 * 60 : 15 * 60
        return Date().timeIntervalSince(lastPing) >= minInterval
    }

    func send(samples: [Sample], pendingAnchors: [String: Data], pendingSleepSigs: [String] = []) throws {
        WatchLog.log("send \(samples.count) samples")
        let battery = WKInterfaceDevice.current().batteryLevel
        let bState = batteryStateString()

        if samples.isEmpty {
            // 空批照常提交游标；若手表正在充电/刚充满，发一条轻量电量心跳
            HealthCollector.commit(anchors: pendingAnchors)
            SleepAggregator.commit(sigs: pendingSleepSigs)
            Status.shared.noteUpToDate(Date())
            guard shouldSendBatteryHeartbeat(battery: Double(battery), state: bState) else {
                return
            }
            WatchLog.log("send battery heartbeat bat=\(Int(battery * 100))% state=\(bState)")
        }

        let (unsentLogs, maxLogSeq) = WatchLog.dumpUnsent()
        let iso = ISO8601DateFormatter()
        let payload: [String: Any] = [
            "source": Config.source,
            "samples": samples.map { $0.asJSON(iso: iso) },
            // 客户端增量日志随行:服务端落盘 data/watch_client_logs.log,
            // 只发上次 200 成功之后的新增行，挂起时段由下一次成功 POST 带出
            "log": unsentLogs,
            // 电量感知(2026-08-20; 2026-12-24 增加充电状态供充满电通知):
            "battery": battery,
            "battery_state": bState,
            // APNs token 随行(2026-08-21):token 轮换自动同步,服务器拿来发静默心跳
            "apns_token": UserDefaults.standard.string(forKey: "apns.token") ?? "",
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-\(UUID().uuidString).json")
        try data.write(to: tmp)

        // 覆盖窗口:后台任务由系统串行调度,与手动触发重叠的概率极小;
        // 即便覆盖也只是丢一次游标提交,下次重查重传,幂等安全。
        let ud = UserDefaults.standard
        if !samples.isEmpty {
            ud.set(pendingAnchors, forKey: Self.pendingKey)
        } else {
            ud.removeObject(forKey: Self.pendingKey)
        }
        if !pendingSleepSigs.isEmpty {
            ud.set(pendingSleepSigs, forKey: Self.pendingSleepSigsKey)
        } else {
            ud.removeObject(forKey: Self.pendingSleepSigsKey)
        }
        ud.set(maxLogSeq, forKey: Self.pendingLogSeqKey)

        stateLock.lock()
        pendingBattery = (Double(battery), bState)
        pendingSampleCount = samples.count
        stateLock.unlock()

        var req = URLRequest(url: Config.endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Config.token, forHTTPHeaderField: "X-Health-Token")
        session.uploadTask(with: req, fromFile: tmp).resume()
        if !samples.isEmpty {
            Status.shared.note(sent: samples.count)
        }
    }

    // WKURLSessionRefreshBackgroundTask 到来时重建同名会话以接住 delegate 回调
    func reconnectBackgroundSession() { _ = session }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let code = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        stateLock.lock()
        let batSnapshot = pendingBattery
        pendingBattery = nil
        pendingSampleCount = 0
        stateLock.unlock()

        if error == nil, (200..<300).contains(code) {
            let ud = UserDefaults.standard
            if let anchors = ud.dictionary(forKey: Self.pendingKey) as? [String: Data] {
                HealthCollector.commit(anchors: anchors)
            }
            if let sigs = ud.stringArray(forKey: Self.pendingSleepSigsKey) {
                SleepAggregator.commit(sigs: sigs)
            }
            let ackSeq = ud.integer(forKey: Self.pendingLogSeqKey)
            if ackSeq > 0 {
                WatchLog.markSent(upTo: ackSeq)
            }
            if let (bat, bst) = batSnapshot, bat >= 0 {
                ud.set(bat, forKey: Self.lastBatteryKey)
                ud.set(bst, forKey: Self.lastBatteryStateKey)
                ud.set(Date(), forKey: Self.lastBatteryPingAtKey)
            }
            Status.shared.note(success: Date())
            WatchLog.log("upload ok code=\(code)")
            EndpointSelector.shared.noteSuccess()
            WidgetCenter.shared.reloadTimelines(ofKind: "CollarComplication")
        } else {
            Status.shared.note(failure: code, message: error?.localizedDescription)
            WatchLog.log("upload fail code=\(code) err=\(error?.localizedDescription ?? "none")")
            // 出门兜底（2026-08-24）：失败探隧道切换端点，下一轮走新端点
            Task { _ = await EndpointSelector.shared.noteFailure() }
            // 失败提前重试(2026-08-19):原来只能等 15-35min 下一档,现在约 15min 后再来一次
            Scheduler.scheduleNext()
        }
        let ud = UserDefaults.standard
        ud.removeObject(forKey: Self.pendingKey)
        ud.removeObject(forKey: Self.pendingSleepSigsKey)
        ud.removeObject(forKey: Self.pendingLogSeqKey)
        cleanupTempFiles()
        DispatchQueue.main.async {
            self.pendingSessionTask?()
            self.pendingSessionTask = nil
        }
    }

    private func cleanupTempFiles() {
        let tmp = FileManager.default.temporaryDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: tmp, includingPropertiesForKeys: nil) else { return }
        for f in files where f.lastPathComponent.hasPrefix("upload-")
                          && f.pathExtension == "json" {
            try? FileManager.default.removeItem(at: f)
        }
    }
}
