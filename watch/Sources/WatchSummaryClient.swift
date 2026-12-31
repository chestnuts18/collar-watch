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
    let hrv_latest_at: Double?
    let rhr_bpm: Double?
    let vitals_status: String?
    let vitals_outliers: Int?
    let prescription_mode: String?
    let prescription_short: String?
    let checkin_tag: String?
    let stress: Int?
    let stress_level: String?
    let mood_tag: String?
    let quadrant: String?
    let updated_at: Double?
}

@MainActor
final class WatchSummaryClient: ObservableObject {
    static let shared = WatchSummaryClient()

    @Published var summary: WatchSummaryPayload?
    @Published var checkinBusy = false
    @Published var lastCheckinFeedback: String?

    private static let cacheKey = "watch.summary.cache.v1"
    private var feedbackClearTask: Task<Void, Never>?

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let cached = try? JSONDecoder().decode(WatchSummaryPayload.self, from: data) {
            summary = cached
        }
    }

    func refresh(reloadWidget: Bool = false) async {
        let original = Config.endpoint
        var result: (Data, URLResponse)?
        do {
            result = try await sendGetSummary(base: original, timeout: 6)
        } catch {
            let switched = await EndpointSelector.shared.noteFailure()
            if switched != original {
                result = try? await sendGetSummary(base: switched, timeout: 6)
            }
        }
        guard let (data, resp) = result,
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(WatchSummaryPayload.self, from: data) else {
            return
        }
        summary = decoded
        UserDefaults.standard.set(data, forKey: Self.cacheKey)
        EndpointSelector.shared.noteSuccess()
        if reloadWidget {
            WidgetCenter.shared.reloadTimelines(ofKind: "CollarComplication")
        }
    }

    private func setTransientFeedback(_ msg: String) {
        feedbackClearTask?.cancel()
        lastCheckinFeedback = msg
        feedbackClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            self?.lastCheckinFeedback = nil
        }
    }

    func sendCheckin(tag: String, note: String = "") async -> Bool {
        guard !checkinBusy else { return false }
        checkinBusy = true
        defer { checkinBusy = false }

        let body: [String: Any] = ["tag": tag, "note": note]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return false }

        let original = Config.endpoint
        var ok = await sendPostCheckin(base: original, bodyData: bodyData, timeout: 8)
        if !ok {
            let switched = await EndpointSelector.shared.noteFailure()
            if switched != original {
                ok = await sendPostCheckin(base: switched, bodyData: bodyData, timeout: 6)
            }
        }
        if ok {
            WKInterfaceDevice.current().play(.success)
            let hm = Date().formatted(date: .omitted, time: .shortened)
            setTransientFeedback("已记下 · \(hm)")
            if ["happy", "miss_you", "irritable", "angry", "aggrieved", "calm"].contains(tag) {
                Task { await HealthCollector.shared.saveStateOfMind(tag: tag) }
            }
            await refresh(reloadWidget: true)
            WidgetCenter.shared.reloadTimelines(ofKind: "CollarComplication")
        } else {
            WKInterfaceDevice.current().play(.failure)
            setTransientFeedback("发送失败")
        }
        return ok
    }

    private func sendGetSummary(base: URL, timeout: TimeInterval) async throws -> (Data, URLResponse) {
        var req = URLRequest(url: base.appendingPathComponent("summary"))
        req.httpMethod = "GET"
        req.setValue(Config.token, forHTTPHeaderField: "X-Health-Token")
        req.timeoutInterval = timeout
        return try await URLSession.shared.data(for: req)
    }

    private func sendPostCheckin(base: URL, bodyData: Data, timeout: TimeInterval) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("checkin"))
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
