import WidgetKit
import SwiftUI

struct WidgetSummarySnapshot: Codable {
    let battery: Int?
    let level_short: String?
    let vitals_status: String?
}

struct CollarEntry: TimelineEntry {
    let date: Date
    let battery: Int?
    let levelShort: String?
    let vitalsAlert: Bool
}

struct CollarProvider: TimelineProvider {
    private static let cacheKey = "widget.summary.cache.v1"
    private static let endpoints = [
        "http://192.168.3.218:8080/api/health/watch/summary",
        "https://api-b3eac1ab.kuriyu.love/api/health/watch/summary",
        "https://api-5d158ee9.kuriyu.love/api/health/watch/summary",
    ]

    func placeholder(in context: Context) -> CollarEntry {
        CollarEntry(date: .now, battery: 82, levelShort: "满电", vitalsAlert: false)
    }

    func getSnapshot(in context: Context, completion: @escaping (CollarEntry) -> Void) {
        completion(cachedEntry() ?? CollarEntry(date: .now, battery: 82, levelShort: "满电", vitalsAlert: false))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CollarEntry>) -> Void) {
        Task {
            let entry = await fetchOrCachedEntry()
            let next = Calendar.current.date(byAdding: .minute, value: 30, to: .now)
                ?? Date().addingTimeInterval(1800)
            completion(Timeline(entries: [entry], policy: .after(next)))
        }
    }

    private func cachedEntry() -> CollarEntry? {
        guard let data = UserDefaults.standard.data(forKey: Self.cacheKey),
              let snap = try? JSONDecoder().decode(WidgetSummarySnapshot.self, from: data) else {
            return nil
        }
        return CollarEntry(
            date: .now,
            battery: snap.battery,
            levelShort: snap.level_short,
            vitalsAlert: snap.vitals_status == "alert"
        )
    }

    private func fetchOrCachedEntry() async -> CollarEntry {
        let token = Bundle.main.object(forInfoDictionaryKey: "WATCH_HEALTH_TOKEN") as? String ?? ""
        if !token.isEmpty {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 3
            cfg.timeoutIntervalForResource = 4
            let session = URLSession(configuration: cfg)
            for rawUrl in Self.endpoints {
                guard let url = URL(string: rawUrl) else { continue }
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.setValue(token, forHTTPHeaderField: "X-Health-Token")
                req.timeoutInterval = 3
                if let (data, resp) = try? await session.data(for: req),
                   (resp as? HTTPURLResponse)?.statusCode == 200,
                   let snap = try? JSONDecoder().decode(WidgetSummarySnapshot.self, from: data) {
                    UserDefaults.standard.set(data, forKey: Self.cacheKey)
                    return CollarEntry(
                        date: .now,
                        battery: snap.battery,
                        levelShort: snap.level_short,
                        vitalsAlert: snap.vitals_status == "alert"
                    )
                }
            }
        }
        return cachedEntry() ?? CollarEntry(date: .now, battery: nil, levelShort: nil, vitalsAlert: false)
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

    var body: some View {
        Group {
            if let bat = entry.battery {
                switch family {
                case .accessoryInline:
                    Text("⚡ \(bat) · \(entry.levelShort ?? "")")
                case .accessoryCorner:
                    Text("\(bat)")
                        .font(.system(.title2, design: .rounded).weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(tintColor)
                        .widgetLabel {
                            Text("⚡ \(entry.levelShort ?? "电量")")
                        }
                default:
                    Gauge(value: Double(bat), in: 0...100) {
                        Text(entry.vitalsAlert ? "⚠️" : "⚡")
                    } currentValueLabel: {
                        Text("\(bat)")
                            .font(.system(.title3, design: .rounded).weight(.bold))
                            .monospacedDigit()
                    }
                    .gaugeStyle(.accessoryCircular)
                    .tint(tintColor)
                }
            } else {
                Image(systemName: "heart.fill")
                    .resizable()
                    .scaledToFit()
                    .padding(2)
                    .widgetAccentable()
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
        .description("实时身体电量并保持后台上报。")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline])
    }
}
