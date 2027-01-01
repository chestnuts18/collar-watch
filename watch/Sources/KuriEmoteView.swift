import ImageIO
import SwiftUI

struct KuriEmoteState {
    let key: String
    let title: String
    let tintColor: Color
    let bgGlowColor: Color
}

func colorPairFromTintName(_ name: String?) -> (tint: Color, glow: Color) {
    switch (name ?? "").lowercased() {
    case "red":
        return (.red, .red)
    case "orange":
        return (.orange, .orange)
    case "yellow":
        return (.yellow, .orange)
    case "green":
        return (.green, .green)
    case "indigo":
        return (.indigo, .indigo)
    case "pink":
        return (.pink, .pink)
    default:
        return (.mint, .mint)
    }
}

func resolveKuriEmote(summary: WatchSummaryPayload?) -> KuriEmoteState {
    guard let s = summary else {
        return KuriEmoteState(
            key: "steady",
            title: "等待同步",
            tintColor: .mint,
            bgGlowColor: .cyan
        )
    }

    if let key = s.kuri_key, !key.isEmpty,
       let title = s.kuri_title, !title.isEmpty {
        let pair = colorPairFromTintName(s.kuri_tint)
        return KuriEmoteState(
            key: key,
            title: title,
            tintColor: pair.tint,
            bgGlowColor: pair.glow
        )
    }

    if s.vitals_status == "alert" {
        return KuriEmoteState(
            key: "sick",
            title: "注意体征",
            tintColor: Color(red: 1.0, green: 0.38, blue: 0.38),
            bgGlowColor: .red
        )
    }

    switch s.mood_tag ?? "" {
    case "angry":
        return KuriEmoteState(key: "angry", title: "生气气", tintColor: .red, bgGlowColor: .red)
    case "irritable":
        return KuriEmoteState(key: "irritable", title: "烦躁炸毛", tintColor: .orange, bgGlowColor: .orange)
    case "aggrieved":
        return KuriEmoteState(key: "aggrieved", title: "委屈抱抱", tintColor: .indigo, bgGlowColor: .indigo)
    case "miss_you":
        return KuriEmoteState(key: "miss_you", title: "想老公啦", tintColor: .pink, bgGlowColor: .pink)
    case "happy":
        return KuriEmoteState(key: "happy", title: "开心雀跃", tintColor: .yellow, bgGlowColor: .orange)
    case "calm":
        return KuriEmoteState(key: "relaxed", title: "松弛惬意", tintColor: .green, bgGlowColor: .green)
    default:
        break
    }

    switch s.checkin_tag ?? "" {
    case "headache":
        return KuriEmoteState(key: "dizzy", title: "头疼歇会", tintColor: .indigo, bgGlowColor: .indigo)
    case "period_pain":
        return KuriEmoteState(
            key: "sick",
            title: "姨妈不适",
            tintColor: Color(red: 1.0, green: 0.38, blue: 0.45),
            bgGlowColor: .red
        )
    case "tired":
        return KuriEmoteState(key: "battery_low", title: "电量告急", tintColor: .indigo, bgGlowColor: .indigo)
    case "energized":
        return KuriEmoteState(key: "battery_charge", title: "满血复活", tintColor: .green, bgGlowColor: .green)
    default:
        break
    }

    if s.quadrant == "excited" {
        return KuriEmoteState(key: "happy", title: "兴奋雀跃", tintColor: .yellow, bgGlowColor: .orange)
    }
    if let st = s.stress {
        if st > 75 {
            return KuriEmoteState(key: "high_stress", title: "压力山大", tintColor: .red, bgGlowColor: .red)
        }
        if st > 50 {
            return KuriEmoteState(key: "tense", title: "注意压力", tintColor: .orange, bgGlowColor: .orange)
        }
    }
    if let bat = s.battery, bat < 50 {
        return KuriEmoteState(key: "battery_low", title: "电量偏低", tintColor: .indigo, bgGlowColor: .indigo)
    }
    if let st = s.stress, st <= 25 {
        return KuriEmoteState(key: "relaxed", title: "松弛惬意", tintColor: .green, bgGlowColor: .green)
    }
    return KuriEmoteState(key: "steady", title: "状态平稳", tintColor: .mint, bgGlowColor: .mint)
}

struct AnimatedKuriView: View {
    let emoteKey: String

    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @State private var frames: [CGImage] = []
    @State private var frameDelay: Double = 0.08
    @State private var loadedKey: String = ""

    var body: some View {
        Group {
            if !frames.isEmpty {
                if isLuminanceReduced {
                    Image(decorative: frames[0], scale: 2.0)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                } else {
                    TimelineView(.animation(minimumInterval: max(0.05, frameDelay))) { context in
                        let idx = Int(context.date.timeIntervalSinceReferenceDate / max(0.05, frameDelay)) % max(1, frames.count)
                        Image(decorative: frames[idx], scale: 2.0)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                    }
                }
            } else {
                Image("kuri_\(emoteKey)")
                    .resizable()
                    .scaledToFit()
            }
        }
        .onAppear {
            loadIfNeeded(for: emoteKey)
        }
        .onChange(of: emoteKey) { _, newKey in
            loadIfNeeded(for: newKey)
        }
    }

    private func loadIfNeeded(for key: String) {
        guard loadedKey != key else { return }
        let resName = "kuri_\(key)"
        guard let url = Bundle.main.url(forResource: resName, withExtension: "gif")
                ?? Bundle.main.url(forResource: resName, withExtension: "gif", subdirectory: "Emotes"),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            frames = []
            loadedKey = key
            return
        }

        let count = CGImageSourceGetCount(src)
        var decoded: [CGImage] = []
        decoded.reserveCapacity(count)
        var delaySum: Double = 0
        var delayCount: Int = 0

        for i in 0..<count {
            if let img = CGImageSourceCreateImageAtIndex(src, i, nil) {
                decoded.append(img)
            }
            if let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any],
               let gifDict = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
                let d = (gifDict[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                    ?? (gifDict[kCGImagePropertyGIFDelayTime] as? Double)
                    ?? 0.08
                delaySum += max(0.04, d)
                delayCount += 1
            }
        }

        frames = decoded
        frameDelay = delayCount > 0 ? max(0.05, delaySum / Double(delayCount)) : 0.08
        loadedKey = key
    }
}
