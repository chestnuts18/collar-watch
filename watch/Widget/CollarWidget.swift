import WidgetKit
import SwiftUI

struct WidgetSummarySnapshot: Codable, Sendable {
    let battery: Int?
    let level_short: String?
    let vitals_status: String?
    let hrv_ms: Double?
    let hrv_latest_at: Double?
    let latest_hr_bpm: Double?
    let stress: Int?
    let stress_level: String?
    let checkin_tag: String?
    let mood_tag: String?
    let quadrant: String?
    let kuri_key: String?
    let kuri_title: String?
    let kuri_tint: String?
    let updated_at: Double?
}

struct CollarEntry: TimelineEntry {
    let date: Date
    let battery: Int?
    let levelShort: String?
    let vitalsAlert: Bool
    let hrvMs: Double?
    let hrvLatestAt: Double?
    let latestHrBpm: Double?
    let stress: Int?
    let stressLevel: String?
    let checkinTag: String?
    let moodTag: String?
    let quadrant: String?
    let kuriKey: String?
    let kuriTitle: String?
    let kuriTint: String?
}

struct CollarProvider: TimelineProvider {
    private static let cacheKey = "widget.summary.cache.v1"
    private static let lastEndpointIdxKey = "widget.lastEndpointIdx.v1"
    private static let lastLanProbeAtKey = "widget.lastLanProbeAt.v1"
    private static let lastFetchOkAtKey = "widget.lastFetchOkAt.v1"
    private static func summaryURL(infoKey: String) -> String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: infoKey) as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("$(") else { return nil }
        let clean = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        return clean + "/api/health/watch/summary"
    }

    private static let endpoints: [(url: String, timeout: TimeInterval)] = {
        let specs: [(key: String, timeout: TimeInterval)] = [
            ("WATCH_LAN_BASE", 1.2),
            ("WATCH_CN_BASE", 3.5),
            ("WATCH_CF_BASE", 4.0),
        ]
        let list = specs.compactMap { spec in
            summaryURL(infoKey: spec.key).map { (url: $0, timeout: spec.timeout) }
        }
        return list.isEmpty ? [("http://127.0.0.1:8080/api/health/watch/summary", 1.2)] : list
    }()

    func placeholder(in context: Context) -> CollarEntry {
        CollarEntry(
            date: .now,
            battery: 82,
            levelShort: "满电",
            vitalsAlert: false,
            hrvMs: 42,
            hrvLatestAt: Date().timeIntervalSince1970,
            latestHrBpm: 72,
            stress: 38,
            stressLevel: "平稳",
            checkinTag: nil,
            moodTag: nil,
            quadrant: "relaxed",
            kuriKey: "steady",
            kuriTitle: "状态平稳",
            kuriTint: "mint"
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (CollarEntry) -> Void) {
        completion(cachedEntry() ?? placeholder(in: context))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CollarEntry>) -> Void) {
        Task {
            let entry = await fetchOrCachedEntry()
            let next = Calendar.current.date(byAdding: .minute, value: 30, to: .now)
                ?? Date().addingTimeInterval(1800)
            completion(Timeline(entries: [entry], policy: .after(next)))
        }
    }

    private func entry(from snap: WidgetSummarySnapshot) -> CollarEntry {
        CollarEntry(
            date: .now,
            battery: snap.battery,
            levelShort: snap.level_short,
            vitalsAlert: snap.vitals_status == "alert",
            hrvMs: snap.hrv_ms,
            hrvLatestAt: snap.hrv_latest_at,
            latestHrBpm: snap.latest_hr_bpm,
            stress: snap.stress,
            stressLevel: snap.stress_level,
            checkinTag: snap.checkin_tag,
            moodTag: snap.mood_tag,
            quadrant: snap.quadrant,
            kuriKey: snap.kuri_key,
            kuriTitle: snap.kuri_title,
            kuriTint: snap.kuri_tint
        )
    }

    private func cachedEntry() -> CollarEntry? {
        guard let data = UserDefaults.standard.data(forKey: Self.cacheKey),
              let snap = try? JSONDecoder().decode(WidgetSummarySnapshot.self, from: data) else {
            return nil
        }
        return entry(from: snap)
    }

    private struct EndpointFetchHit: Sendable {
        let idx: Int
        let data: Data
        let snap: WidgetSummarySnapshot
    }

    private static func fetchOne(
        idx: Int,
        token: String,
        timeoutOverride: TimeInterval? = nil
    ) async -> EndpointFetchHit? {
        guard idx >= 0 && idx < endpoints.count else { return nil }
        let spec = endpoints[idx]
        guard let url = URL(string: spec.url) else { return nil }
        let timeout = timeoutOverride ?? spec.timeout
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout + 0.5
        let session = URLSession(configuration: cfg)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(token, forHTTPHeaderField: "X-Health-Token")
        req.timeoutInterval = timeout
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let snap = try? JSONDecoder().decode(WidgetSummarySnapshot.self, from: data) else {
            return nil
        }
        return EndpointFetchHit(idx: idx, data: data, snap: snap)
    }

    private func fetchOrCachedEntry() async -> CollarEntry {
        let nowTs = Date().timeIntervalSince1970
        if nowTs - UserDefaults.standard.double(forKey: Self.lastFetchOkAtKey) < 5.0,
           let cached = cachedEntry() {
            return cached
        }
        let token = Bundle.main.object(forInfoDictionaryKey: "WATCH_HEALTH_TOKEN") as? String ?? ""
        if !token.isEmpty {
            let preferredIdx = UserDefaults.standard.integer(forKey: Self.lastEndpointIdxKey)
            let safeIdx = (preferredIdx >= 0 && preferredIdx < Self.endpoints.count) ? preferredIdx : 0

            // 在外网路线时每 10 分钟快速回探一次局域网，回家后自动切回内网
            if safeIdx != 0,
               nowTs - UserDefaults.standard.double(forKey: Self.lastLanProbeAtKey) >= 600 {
                UserDefaults.standard.set(nowTs, forKey: Self.lastLanProbeAtKey)
                if let lanHit = await Self.fetchOne(idx: 0, token: token, timeoutOverride: 0.7) {
                    UserDefaults.standard.set(0, forKey: Self.lastEndpointIdxKey)
                    UserDefaults.standard.set(lanHit.data, forKey: Self.cacheKey)
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastFetchOkAtKey)
                    return entry(from: lanHit.snap)
                }
            }

            // 先试上次成功的端点，在家不打扰外网，出门不傻等 LAN
            if let hit = await Self.fetchOne(idx: safeIdx, token: token) {
                UserDefaults.standard.set(hit.data, forKey: Self.cacheKey)
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastFetchOkAtKey)
                return entry(from: hit.snap)
            }

            // 其余端点并行竞速，谁先 200 OK 立刻采纳并记住新路线
            let restIndices = (0..<Self.endpoints.count).filter { $0 != safeIdx }
            let winner: EndpointFetchHit? = await withTaskGroup(of: EndpointFetchHit?.self) { group in
                for idx in restIndices {
                    group.addTask {
                        await Self.fetchOne(idx: idx, token: token)
                    }
                }
                while let result = await group.next() {
                    if let hit = result {
                        group.cancelAll()
                        return hit
                    }
                }
                return nil
            }

            if let hit = winner {
                UserDefaults.standard.set(hit.idx, forKey: Self.lastEndpointIdxKey)
                UserDefaults.standard.set(hit.data, forKey: Self.cacheKey)
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastFetchOkAtKey)
                return entry(from: hit.snap)
            }
        }
        return cachedEntry() ?? CollarEntry(
            date: .now,
            battery: nil,
            levelShort: nil,
            vitalsAlert: false,
            hrvMs: nil,
            hrvLatestAt: nil,
            latestHrBpm: nil,
            stress: nil,
            stressLevel: nil,
            checkinTag: nil,
            moodTag: nil,
            quadrant: nil,
            kuriKey: nil,
            kuriTitle: nil,
            kuriTint: nil
        )
    }
}

private struct WidgetKuriState {
    let key: String
    let title: String
    let tint: Color
}

private func widgetColor(fromName name: String?) -> Color {
    switch (name ?? "").lowercased() {
    case "red": return .red
    case "orange": return .orange
    case "yellow": return .yellow
    case "green": return .green
    case "indigo": return .indigo
    case "pink": return .pink
    default: return .mint
    }
}

private func resolveWidgetKuri(entry: CollarEntry) -> WidgetKuriState {
    if let k = entry.kuriKey, !k.isEmpty,
       let t = entry.kuriTitle, !t.isEmpty {
        return WidgetKuriState(key: k, title: t, tint: widgetColor(fromName: entry.kuriTint))
    }

    if entry.vitalsAlert {
        return WidgetKuriState(key: "sick", title: "注意体征", tint: Color(red: 1.0, green: 0.4, blue: 0.4))
    }
    switch entry.moodTag ?? "" {
    case "angry":
        return WidgetKuriState(key: "angry", title: "生气气", tint: .red)
    case "irritable":
        return WidgetKuriState(key: "irritable", title: "烦躁炸毛", tint: .orange)
    case "aggrieved":
        return WidgetKuriState(key: "aggrieved", title: "委屈抱抱", tint: .indigo)
    case "miss_you":
        return WidgetKuriState(key: "miss_you", title: "想老公啦", tint: .pink)
    case "happy":
        return WidgetKuriState(key: "happy", title: "开心雀跃", tint: .yellow)
    case "calm":
        return WidgetKuriState(key: "relaxed", title: "松弛惬意", tint: .green)
    default:
        break
    }
    switch entry.checkinTag ?? "" {
    case "headache":
        return WidgetKuriState(key: "dizzy", title: "头疼歇会", tint: .indigo)
    case "period_pain":
        return WidgetKuriState(key: "sick", title: "姨妈不适", tint: .pink)
    case "tired":
        return WidgetKuriState(key: "battery_low", title: "电量告急", tint: .indigo)
    case "energized":
        return WidgetKuriState(key: "battery_charge", title: "满血复活", tint: .green)
    default:
        break
    }
    if entry.quadrant == "excited" {
        return WidgetKuriState(key: "happy", title: "兴奋雀跃", tint: .yellow)
    }
    if let st = entry.stress {
        if st > 75 {
            return WidgetKuriState(key: "high_stress", title: "压力山大", tint: .red)
        }
        if st > 50 {
            return WidgetKuriState(key: "tense", title: "注意压力", tint: .orange)
        }
    }
    if let bat = entry.battery, bat < 50 {
        return WidgetKuriState(key: "battery_low", title: "电量偏低", tint: .indigo)
    }
    if let st = entry.stress, st <= 25 {
        return WidgetKuriState(key: "relaxed", title: "松弛惬意", tint: .green)
    }
    return WidgetKuriState(key: "steady", title: "状态平稳", tint: .mint)
}

private struct StressGradientBar: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    let stress: Int?

    var body: some View {
        GeometryReader { geo in
            let w = max(24, geo.size.width)
            if let st = stress {
                let pct = max(0.0, min(1.0, Double(st) / 100.0))
                let fillW = max(8, w * pct)
                let knobX = max(0, min(w - 9, w * pct - 4.5))
                ZStack(alignment: .leading) {
                    if renderingMode == .fullColor {
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [.green, .yellow, .orange, .red],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(height: 6)
                        Circle()
                            .fill(Color.white)
                            .overlay(Circle().stroke(Color.black.opacity(0.65), lineWidth: 1.5))
                            .frame(width: 9, height: 9)
                            .offset(x: knobX)
                    } else {
                        Capsule()
                            .fill(Color.white.opacity(0.28))
                            .frame(height: 6)
                        Capsule()
                            .fill(Color.white.opacity(0.85))
                            .frame(width: fillW, height: 6)
                        Circle()
                            .fill(Color.white)
                            .frame(width: 9, height: 9)
                            .offset(x: knobX)
                    }
                }
            } else {
                Capsule()
                    .fill(Color.white.opacity(0.20))
                    .frame(height: 6)
                    .padding(.top, 2)
            }
        }
        .frame(height: 10)
    }
}

@ViewBuilder
private func kuriWidgetImage(key: String) -> some View {
    if #available(watchOS 11.0, *) {
        Image("kuri_\(key)")
            .resizable()
            .widgetAccentedRenderingMode(.fullColor)
            .scaledToFit()
    } else {
        Image("kuri_\(key)")
            .resizable()
            .scaledToFit()
    }
}

struct CollarComplicationView: View {
    @Environment(\.widgetFamily) private var family
    var entry: CollarEntry

    private var tintColor: Color {
        guard let bat = entry.battery else { return .pink }
        if entry.vitalsAlert || bat < 50 { return .red }
        if bat < 75 { return .orange }
        return .green
    }

    private func rectangularSubline() -> String {
        var parts: [String] = []
        if let ts = entry.hrvLatestAt, let hrv = entry.hrvMs {
            let tm = Date(timeIntervalSince1970: ts).formatted(date: .omitted, time: .shortened)
            parts.append("\(tm) · \(Int(hrv.rounded()))ms")
        } else if let hrv = entry.hrvMs {
            parts.append("HRV \(Int(hrv.rounded()))ms")
        } else if let hr = entry.latestHrBpm {
            parts.append("♥\(Int(hr.rounded()))")
        }
        if let bat = entry.battery {
            parts.append("⚡\(bat)")
        }
        if parts.isEmpty {
            return "等待手表同步"
        }
        return parts.joined(separator: " ")
    }

    var body: some View {
        Group {
            switch family {
            case .accessoryRectangular:
                let kuri = resolveWidgetKuri(entry: entry)
                HStack(spacing: 6) {
                    kuriWidgetImage(key: kuri.key)
                        .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(kuri.title)
                            .font(.system(size: 13.5, weight: .bold, design: .rounded))
                            .foregroundStyle(kuri.tint)
                            .lineLimit(1)
                        Text(rectangularSubline())
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        StressGradientBar(stress: entry.stress)
                            .padding(.top, 2)
                    }
                }
            case .accessoryInline:
                if let bat = entry.battery {
                    if let st = entry.stress {
                        Text("⚡\(bat) · 压\(st)")
                    } else {
                        Text("⚡ \(bat) · \(entry.levelShort ?? "")")
                    }
                } else {
                    Text("徐聿 · 等待同步")
                }
            case .accessoryCorner:
                if let bat = entry.battery {
                    Text("\(bat)")
                        .font(.system(.title2, design: .rounded).weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(tintColor)
                        .widgetLabel {
                            Text("⚡ \(entry.levelShort ?? "电量")")
                        }
                } else {
                    Image(systemName: "heart.fill")
                        .resizable()
                        .scaledToFit()
                        .padding(2)
                        .widgetAccentable()
                }
            default:
                if let bat = entry.battery {
                    Gauge(value: Double(bat), in: 0...100) {
                        Text(entry.vitalsAlert ? "⚠️" : "⚡")
                    } currentValueLabel: {
                        Text("\(bat)")
                            .font(.system(.title3, design: .rounded).weight(.bold))
                            .monospacedDigit()
                    }
                    .gaugeStyle(.accessoryCircular)
                    .tint(tintColor)
                } else {
                    Image(systemName: "heart.fill")
                        .resizable()
                        .scaledToFit()
                        .padding(2)
                        .widgetAccentable()
                }
            }
        }
        .containerBackground(for: .widget) { Color.clear }
    }
}

@main
struct CollarWidgetBundle: WidgetBundle {
    var body: some Widget { CollarComplication() }
}

struct CollarComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CollarComplication", provider: CollarProvider()) { entry in
            CollarComplicationView(entry: entry)
        }
        .configurationDisplayName("徐聿")
        .description("Kuri 情绪压力小人、实时压力条与身体电量。")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }
}
