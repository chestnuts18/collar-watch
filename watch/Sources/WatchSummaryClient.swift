import Combine
import Foundation
import WatchKit
import WidgetKit

struct WatchSummaryPayload: Codable {
    let ok: Bool?
    let battery: Int?
    let morning_score: Int?
    let level: String?
    let level_short: String?
    let hrv_ms: Double?
    let hrv_sleep_ms: Double?
    let hrv_latest_at: Double?
    let rhr_bpm: Double?
    let latest_hr_bpm: Double?
    let latest_hr_at: Double?
    let steps_today: Int?
    let vitals_status: String?
    let vitals_outliers: Int?
    let prescription_mode: String?
    let prescription_short: String?
    let checkin_tag: String?
    let checkin_active: Bool?
    let stress: Int?
    let stress_level: String?
    let mood_tag: String?
    let mood_active: Bool?
    let quadrant: String?
    let quadrant_label: String?
    let emotion_advice: String?
    let kuri_key: String?
    let kuri_title: String?
    let kuri_tint: String?
    let xuyu_latest_msg: String?
    let xuyu_latest_at: Double?
    let updated_at: Double?
}

@MainActor
final class WatchSummaryClient: ObservableObject {
    static let shared = WatchSummaryClient()

    @Published var summary: WatchSummaryPayload?
    @Published var checkinBusy = false
    @Published var refreshing = false
    @Published var replyBusy = false
    @Published var bodyFeedback: String?
    @Published var moodFeedback: String?
    @Published var replyFeedback: String?

    private static let cacheKey = "watch.summary.cache.v1"
    private static let moodTagSet: Set<String> = [
        "happy", "miss_you", "irritable", "angry", "aggrieved", "calm",
    ]
    private var bodyFeedbackTask: Task<Void, Never>?
    private var moodFeedbackTask: Task<Void, Never>?
    private var replyFeedbackTask: Task<Void, Never>?

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let cached = try? JSONDecoder().decode(WatchSummaryPayload.self, from: data) {
            summary = cached
        }
    }

    @discardableResult
    func refresh(reloadWidget: Bool = false) async -> Bool {
        refreshing = true
        defer { refreshing = false }

        let original = Config.endpoint
        var result: (Data, URLResponse)?
        do {
            result = try await sendGet(path: "summary", base: original, timeout: 6)
        } catch {
            let switched = await EndpointSelector.shared.noteFailure()
            if switched != original {
                result = try? await sendGet(path: "summary", base: switched, timeout: 6)
            }
        }
        guard let (data, resp) = result,
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(WatchSummaryPayload.self, from: data) else {
            return false
        }
        summary = decoded
        UserDefaults.standard.set(data, forKey: Self.cacheKey)
        EndpointSelector.shared.noteSuccess()
        if reloadWidget {
            WidgetCenter.shared.reloadTimelines(ofKind: "CollarComplication")
        }
        return true
    }

    private func setFeedback(kind: String, msg: String) {
        switch kind {
        case "body":
            bodyFeedbackTask?.cancel()
            bodyFeedback = msg
            bodyFeedbackTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled else { return }
                self?.bodyFeedback = nil
            }
        case "reply":
            replyFeedbackTask?.cancel()
            replyFeedback = msg
            replyFeedbackTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled else { return }
                self?.replyFeedback = nil
            }
        default:
            moodFeedbackTask?.cancel()
            moodFeedback = msg
            moodFeedbackTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled else { return }
                self?.moodFeedback = nil
            }
        }
    }

    func sendCheckin(tag: String, note: String = "") async -> Bool {
        guard !checkinBusy else { return false }
        checkinBusy = true
        defer { checkinBusy = false }

        let isMood = Self.moodTagSet.contains(tag) || tag == "clear_mood"
        let kind = isMood ? "mood" : "body"

        let effectiveTag: String
        if note.isEmpty && ((isMood && summary?.mood_tag == tag) || (!isMood && summary?.checkin_tag == tag)) {
            effectiveTag = isMood ? "clear_mood" : "clear_body"
        } else {
            effectiveTag = tag
        }

        let isClear = (effectiveTag == "clear_mood" || effectiveTag == "clear_body")
        let body: [String: Any] = ["tag": effectiveTag, "note": note]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return false }

        let ok = await postJSON(path: "checkin", bodyData: bodyData, timeout: 8)
        if ok {
            WKInterfaceDevice.current().play(.success)
            let hm = Date().formatted(date: .omitted, time: .shortened)
            setFeedback(kind: kind, msg: isClear ? "已取消 · \(hm)" : "已记下 · \(hm)")
            if !isClear && isMood {
                Task { await HealthCollector.shared.saveStateOfMind(tag: effectiveTag) }
            }
            let refreshed = await refresh(reloadWidget: true)
            if !refreshed {
                WidgetCenter.shared.reloadTimelines(ofKind: "CollarComplication")
            }
        } else {
            WKInterfaceDevice.current().play(.failure)
            setFeedback(kind: kind, msg: "发送失败")
        }
        return ok
    }

    func sendWatchReply(text: String, source: String = "watch_voice") async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !replyBusy else { return false }
        replyBusy = true
        defer { replyBusy = false }

        let body: [String: Any] = ["text": String(trimmed.prefix(300)), "source": source]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return false }

        let ok = await postJSON(path: "reply", bodyData: bodyData, timeout: 8)
        if ok {
            WKInterfaceDevice.current().play(.success)
            let hm = Date().formatted(date: .omitted, time: .shortened)
            setFeedback(kind: "reply", msg: "已发给徐聿 · \(hm)")
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                _ = await self?.refresh(reloadWidget: false)
            }
        } else {
            WKInterfaceDevice.current().play(.failure)
            setFeedback(kind: "reply", msg: "发送失败，待会再试")
        }
        return ok
    }

    func reportManualMeasure(avg: Double, min: Double, max: Double, count: Int) async {
        guard count > 0 else { return }
        let body: [String: Any] = [
            "heart_rate_average": avg.rounded(),
            "heart_rate_minimum": min.rounded(),
            "heart_rate_maximum": max.rounded(),
            "sample_count": count,
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return }
        _ = await postJSON(path: "manual-measure", bodyData: bodyData, timeout: 8)
        await refresh(reloadWidget: true)
    }

    private func postJSON(path: String, bodyData: Data, timeout: TimeInterval) async -> Bool {
        let original = Config.endpoint
        if await sendPost(path: path, base: original, bodyData: bodyData, timeout: timeout) {
            EndpointSelector.shared.noteSuccess()
            return true
        }
        let switched = await EndpointSelector.shared.noteFailure()
        if switched != original {
            return await sendPost(path: path, base: switched, bodyData: bodyData, timeout: 6)
        }
        return false
    }

    private func sendGet(path: String, base: URL, timeout: TimeInterval) async throws -> (Data, URLResponse) {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "GET"
        req.setValue(Config.token, forHTTPHeaderField: "X-Health-Token")
        req.timeoutInterval = timeout
        return try await URLSession.shared.data(for: req)
    }

    private func sendPost(path: String, base: URL, bodyData: Data, timeout: TimeInterval) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Config.token, forHTTPHeaderField: "X-Health-Token")
        req.timeoutInterval = timeout
        req.httpBody = bodyData
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            return (resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
        } catch {
            return false
        }
    }
}
