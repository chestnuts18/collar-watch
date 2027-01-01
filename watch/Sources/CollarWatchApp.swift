import SwiftUI
import HealthKit
import UserNotifications
import WatchKit

@main
struct CollarWatchApp: App {
    @WKApplicationDelegateAdaptor(ExtensionDelegate.self) var delegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup { StatusView() }
            .onChange(of: scenePhase) { _, phase in
                // 抬腕/打开 app 一到前台就立即上报一次,并重排后台链。
                // 抬腕即催:想刷新数据,看一眼手表就行。
                if phase == .active {
                    Scheduler.scheduleNext()
                    Task { await Scheduler.runCycle(foreground: true, force: true) }
                    Task { await WatchSummaryClient.shared.refresh() }
                    Task { await Status.shared.refreshPermissions() }
                }
            }
    }
}

// 运行状态,给 UI 看 + UserDefaults 持久化(app 被杀后重启仍能看到上次战果)
final class Status: ObservableObject {
    static let shared = Status()
    @Published var lastSuccess: Date?
    @Published var lastUpToDate: Date?
    @Published var lastBatchSize: Int = 0
    @Published var lastFailure: String?
    @Published var lastBackgroundWake: Date?
    @Published var authorized = false
    @Published var notifAuthorized: Bool?   // nil=未知;true=已授权(含 provisional);false=被拒

    private init() {
        let ud = UserDefaults.standard
        lastSuccess = ud.object(forKey: "st.lastSuccess") as? Date
        lastUpToDate = ud.object(forKey: "st.lastUpToDate") as? Date
        lastBatchSize = ud.integer(forKey: "st.lastBatch")
        lastFailure = ud.string(forKey: "st.lastFailure")
        lastBackgroundWake = ud.object(forKey: "st.lastBgWake") as? Date
        authorized = ud.bool(forKey: "st.hkAuthorized")
    }

    func setHealthAuthorized(_ ok: Bool) {
        DispatchQueue.main.async {
            self.authorized = ok
            UserDefaults.standard.set(ok, forKey: "st.hkAuthorized")
        }
    }

    func refreshPermissions() async {
        let hkOk = await HealthCollector.shared.isAuthorizationSatisfied()
        let s = await UNUserNotificationCenter.current().notificationSettings()
        let notifOk = (s.authorizationStatus == .authorized || s.authorizationStatus == .provisional)
        await MainActor.run {
            self.authorized = hkOk
            UserDefaults.standard.set(hkOk, forKey: "st.hkAuthorized")
            self.notifAuthorized = notifOk
        }
    }

    // 定时链专用观测:后台被系统叫醒的时刻。真机上这行时间在动=定时导出活着。
    func noteBackgroundWake(_ at: Date) {
        DispatchQueue.main.async {
            self.lastBackgroundWake = at
            UserDefaults.standard.set(at, forKey: "st.lastBgWake")
        }
    }

    func note(sent count: Int) {
        DispatchQueue.main.async {
            self.lastBatchSize = count
            UserDefaults.standard.set(count, forKey: "st.lastBatch")
        }
    }

    func note(success at: Date) {
        DispatchQueue.main.async {
            self.lastSuccess = at
            self.lastUpToDate = at
            self.lastFailure = nil
            let ud = UserDefaults.standard
            ud.set(at, forKey: "st.lastSuccess")
            ud.set(at, forKey: "st.lastUpToDate")
            ud.removeObject(forKey: "st.lastFailure")
        }
    }

    func noteUpToDate(_ at: Date) {
        DispatchQueue.main.async {
            self.lastUpToDate = at
            self.lastFailure = nil
            let ud = UserDefaults.standard
            ud.set(at, forKey: "st.lastUpToDate")
            ud.removeObject(forKey: "st.lastFailure")
        }
    }

    func note(failure code: Int, message: String?) {
        DispatchQueue.main.async {
            self.lastFailure = code > 0 ? "HTTP \(code)" : (message ?? "未知错误")
            UserDefaults.standard.set(self.lastFailure, forKey: "st.lastFailure")
        }
    }
}

struct StatusView: View {
    @StateObject private var status = Status.shared
    @StateObject private var measurer = WorkoutMeasurer.shared
    @StateObject private var liveWorkout = LiveWorkoutManager.shared
    @StateObject private var summaryClient = WatchSummaryClient.shared
    @State private var busy = false
    @State private var showWorkoutPicker = false
    @State private var showEndConfirm = false
    @State private var showBreathing = false
    @State private var replyDraft = ""
    @State private var moodNoteTarget: (tag: String, title: String)?
    @State private var moodNoteDraft = ""
    @State private var moodNoteHideTask: Task<Void, Never>?

    private let iceLakeBlue = Color(red: 0.357, green: 0.553, blue: 0.937)

    private func batteryTint(_ score: Int) -> Color {
        if score >= 75 { return .green }
        if score >= 50 { return .orange }
        return .red
    }

    private func stressTint(_ score: Int) -> Color {
        if score <= 25 { return .green }
        if score <= 50 { return .mint }
        if score <= 75 { return .orange }
        return .red
    }

    @ViewBuilder
    private func checkinButton(_ title: String, tag: String) -> some View {
        let isSelected = summaryClient.summary?.checkin_tag == tag
        Button(title) {
            Task { await summaryClient.sendCheckin(tag: tag) }
        }
        .tint(isSelected ? iceLakeBlue : nil)
    }

    @ViewBuilder
    private func moodButton(_ title: String, tag: String) -> some View {
        let isSelected = summaryClient.summary?.mood_tag == tag
        Button(title) {
            if isSelected {
                moodNoteHideTask?.cancel()
                moodNoteTarget = nil
                moodNoteDraft = ""
                Task { await summaryClient.sendCheckin(tag: tag) }
            } else {
                moodNoteDraft = ""
                moodNoteTarget = (tag, title)
                moodNoteHideTask?.cancel()
                moodNoteHideTask = Task {
                    try? await Task.sleep(nanoseconds: 18_000_000_000)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        if moodNoteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            moodNoteTarget = nil
                        }
                    }
                }
                Task { await summaryClient.sendCheckin(tag: tag) }
            }
        }
        .tint(isSelected ? Color.pink : nil)
    }

    private func submitReply() {
        let text = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        replyDraft = ""
        Task {
            _ = await summaryClient.sendWatchReply(text: text, source: "watch_voice")
        }
    }

    private func submitMoodNote() {
        guard let target = moodNoteTarget else { return }
        let note = moodNoteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        moodNoteHideTask?.cancel()
        moodNoteTarget = nil
        moodNoteDraft = ""
        guard !note.isEmpty else { return }
        Task {
            _ = await summaryClient.sendCheckin(tag: target.tag, note: note)
        }
    }

    private var notifLabel: String {
        switch status.notifAuthorized {
        case .some(true): return "通知已授权 ✓"
        case .some(false): return "通知未授权 ✗ 重试"
        case .none: return "通知授权"
        }
    }

    private func formatElapsed(_ secs: Int) -> String {
        let h = secs / 3600
        let m = (secs % 3600) / 60
        let s = secs % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private func heroSubline(summary s: WatchSummaryPayload?) -> String {
        guard let s = s else { return "抬腕等待同步数据…" }
        var parts: [String] = []
        if let ts = s.hrv_latest_at, let hrv = s.hrv_ms {
            let tm = Date(timeIntervalSince1970: ts).formatted(date: .omitted, time: .shortened)
            parts.append("\(tm) · \(Int(hrv.rounded()))ms")
        } else if let hrv = s.hrv_ms {
            parts.append("\(Int(hrv.rounded()))ms")
        } else if let bat = s.battery {
            parts.append("⚡\(bat)分")
        }
        if let st = s.stress {
            parts.append("压力\(st)")
        }
        return parts.isEmpty ? (s.prescription_short ?? "已连线") : parts.joined(separator: " · ")
    }

    private func heroMetricsLine(summary s: WatchSummaryPayload?) -> String {
        guard let s = s else { return "" }
        var parts: [String] = []
        if let hr = s.latest_hr_bpm {
            parts.append("♥\(Int(hr.rounded()))")
        }
        if let steps = s.steps_today, steps > 0 {
            parts.append("👣\(steps)")
        }
        return parts.joined(separator: " · ")
    }

    private func heroTopRight(summary s: WatchSummaryPayload?) -> String {
        guard let s = s else { return "HRV" }
        if let bat = s.battery {
            return "⚡\(bat)"
        }
        return "HRV"
    }

    private func shouldHighlightBreathing(summary s: WatchSummaryPayload?, emoteKey: String) -> Bool {
        if let st = s?.stress, st >= 65 { return true }
        if let m = s?.mood_tag, ["angry", "irritable", "aggrieved"].contains(m) { return true }
        return ["high_stress", "tense", "angry", "irritable", "aggrieved"].contains(emoteKey)
    }

    var body: some View {
        Group {
            if liveWorkout.isActive {
                let zone = liveWorkout.heartRateZone
                ScrollView {
                    VStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Image(systemName: liveWorkout.currentPreset.icon)
                                .foregroundStyle(.pink)
                            Text(liveWorkout.currentPreset.title)
                                .font(.footnote.weight(.semibold))
                            Spacer()
                            Text(formatElapsed(liveWorkout.elapsedSeconds))
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Image(systemName: "heart.fill")
                                .foregroundStyle(.pink)
                                .symbolEffect(.pulse, isActive: !liveWorkout.isPaused)
                            Text(liveWorkout.currentHeartRate > 0
                                 ? "\(Int(liveWorkout.currentHeartRate))"
                                 : "…")
                                .font(.system(size: 30, weight: .bold, design: .rounded))
                                .monospacedDigit()
                            if liveWorkout.currentHeartRate > 0 {
                                Text("bpm")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 1)

                        VStack(spacing: 3) {
                            HStack(spacing: 4) {
                                Text(zone.label)
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(zone.color)
                                Text("· \(Int(liveWorkout.activeEnergyKcal)) 千卡"
                                     + (liveWorkout.isPaused ? " · 暂停" : ""))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.white.opacity(0.18)).frame(height: 5)
                                    Capsule()
                                        .fill(zone.color)
                                        .frame(width: max(8, geo.size.width * zone.progress), height: 5)
                                }
                            }
                            .frame(height: 6)
                            .padding(.horizontal, 12)
                        }

                        if liveWorkout.ending {
                            Text("正在保存收尾…")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if let err = liveWorkout.syncError {
                            Text(err)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        } else if let syncAt = liveWorkout.lastSyncAt {
                            Text("已直播 \(syncAt.formatted(date: .omitted, time: .shortened))")
                                .font(.caption2)
                                .foregroundStyle(.green)
                        }

                        HStack(spacing: 6) {
                            Button(liveWorkout.isPaused ? "继续" : "暂停") {
                                liveWorkout.togglePause()
                            }
                            .disabled(liveWorkout.ending)

                            Button("结束") {
                                showEndConfirm = true
                            }
                            .tint(.red)
                            .disabled(liveWorkout.ending)
                        }
                        .font(.footnote)
                    }
                }
            } else {
                let emote = resolveKuriEmote(summary: summaryClient.summary)
                let metricsLine = heroMetricsLine(summary: summaryClient.summary)
                let needBreath = shouldHighlightBreathing(summary: summaryClient.summary, emoteKey: emote.key)
                TabView {
                    // Page 1: Kuri 全屏主页
                    ZStack {
                        RadialGradient(
                            colors: [emote.bgGlowColor.opacity(0.46), Color.black],
                            center: .center,
                            startRadius: 6,
                            endRadius: 118
                        )
                        .ignoresSafeArea()

                        VStack(spacing: 2) {
                            HStack {
                                if measurer.measuring {
                                    HStack(spacing: 3) {
                                        Image(systemName: "heart.fill")
                                            .foregroundStyle(.pink)
                                            .symbolEffect(.pulse)
                                        Text(measurer.currentHeartRate > 0
                                             ? "\(Int(measurer.currentHeartRate)) · \(measurer.secondsLeft)s"
                                             : "测心跳 \(measurer.secondsLeft)s")
                                            .monospacedDigit()
                                    }
                                    .font(.caption2.weight(.semibold))
                                } else if summaryClient.refreshing {
                                    Text("刷新中…")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("徐聿")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(heroTopRight(summary: summaryClient.summary))
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8)

                            Spacer(minLength: 0)

                            AnimatedKuriView(emoteKey: emote.key)
                                .frame(width: 90, height: 90)
                                .onTapGesture {
                                    WKInterfaceDevice.current().play(.click)
                                    Task { await WatchSummaryClient.shared.refresh(reloadWidget: true) }
                                }

                            Text(emote.title)
                                .font(.system(size: 18, weight: .bold, design: .rounded))
                                .foregroundStyle(emote.tintColor)
                                .lineLimit(1)

                            Text(heroSubline(summary: summaryClient.summary))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            if !metricsLine.isEmpty {
                                Text(metricsLine)
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(Color.secondary.opacity(0.9))
                                    .lineLimit(1)
                            }

                            if needBreath {
                                Button {
                                    showBreathing = true
                                } label: {
                                    Text("🫧 喘口气")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(iceLakeBlue)
                                .controlSize(.mini)
                                .padding(.top, 1)
                            } else if let msg = summaryClient.summary?.xuyu_latest_msg, !msg.isEmpty {
                                Text("💙 \(msg)")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(iceLakeBlue.opacity(0.95))
                                    .lineLimit(1)
                                    .padding(.horizontal, 6)
                            } else {
                                Text("左滑传话 / 心情 →")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.bottom, 4)
                    }

                    // Page 2: 传纸条 & 此刻心情
                    ScrollView {
                        VStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 4) {
                                    Text("💙 徐聿刚说")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(iceLakeBlue)
                                    Spacer()
                                    if let msgAt = summaryClient.summary?.xuyu_latest_at {
                                        Text(Date(timeIntervalSince1970: msgAt).formatted(date: .omitted, time: .shortened))
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                if let msg = summaryClient.summary?.xuyu_latest_msg, !msg.isEmpty {
                                    Text(msg)
                                        .font(.caption2)
                                        .foregroundStyle(.primary)
                                        .lineLimit(4)
                                } else {
                                    Text("点这里刷新他最新那句话")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(7)
                            .background(iceLakeBlue.opacity(0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .onTapGesture {
                                WKInterfaceDevice.current().play(.click)
                                Task { await WatchSummaryClient.shared.refresh() }
                            }

                            VStack(spacing: 4) {
                                TextField("🎙️ 说一句给徐聿", text: $replyDraft)
                                    .font(.caption2)
                                    .submitLabel(.send)
                                    .onSubmit { submitReply() }
                                    .disabled(summaryClient.replyBusy)

                                HStack(spacing: 4) {
                                    Button("😽想你") {
                                        Task { _ = await summaryClient.sendWatchReply(text: "想你啦", source: "watch_quick") }
                                    }
                                    Button("💼在忙") {
                                        Task { _ = await summaryClient.sendWatchReply(text: "在忙，晚点回你", source: "watch_quick") }
                                    }
                                    Button("🏠回家") {
                                        Task { _ = await summaryClient.sendWatchReply(text: "准备回家啦", source: "watch_quick") }
                                    }
                                }
                                .font(.caption2)
                                .buttonStyle(.bordered)
                                .disabled(summaryClient.replyBusy)

                                if let rf = summaryClient.replyFeedback, !rf.isEmpty {
                                    Text(rf)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Divider().opacity(0.35)

                            HStack(spacing: 4) {
                                Image(systemName: "sparkles").foregroundStyle(.pink)
                                Text("此刻心情（再点取消）").font(.caption2.weight(.semibold))
                            }

                            VStack(spacing: 4) {
                                HStack(spacing: 4) {
                                    moodButton("😻开心", tag: "happy")
                                    moodButton("😽想你", tag: "miss_you")
                                }
                                HStack(spacing: 4) {
                                    moodButton("🙀烦躁", tag: "irritable")
                                    moodButton("😾生气", tag: "angry")
                                }
                                HStack(spacing: 4) {
                                    moodButton("😿委屈", tag: "aggrieved")
                                    moodButton("🐱平静", tag: "calm")
                                }
                                if let target = moodNoteTarget {
                                    HStack(spacing: 4) {
                                        TextField("🎙️ \(target.title)原因(可选)", text: $moodNoteDraft)
                                            .font(.caption2)
                                            .submitLabel(.send)
                                            .onSubmit { submitMoodNote() }
                                        Button("✕") {
                                            moodNoteHideTask?.cancel()
                                            moodNoteTarget = nil
                                            moodNoteDraft = ""
                                        }
                                        .font(.caption2)
                                        .buttonStyle(.plain)
                                        .foregroundStyle(.secondary)
                                    }
                                }
                                if let fb = summaryClient.moodFeedback, !fb.isEmpty {
                                    Text(fb)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .font(.caption2)
                            .buttonStyle(.bordered)
                            .disabled(summaryClient.checkinBusy)
                        }
                    }

                    // Page 3: 身体电量 & 体感 & 快捷行动
                    ScrollView {
                        VStack(spacing: 6) {
                            HStack(spacing: 4) {
                                Image(systemName: "heart.circle.fill").foregroundStyle(.pink)
                                Text("电量 & 行动").font(.footnote.weight(.semibold))
                            }

                            if measurer.measuring {
                                VStack(spacing: 2) {
                                    Image(systemName: "heart.fill")
                                        .foregroundStyle(.pink)
                                        .symbolEffect(.pulse)
                                    Text(measurer.currentHeartRate > 0
                                         ? "\(Int(measurer.currentHeartRate)) bpm" : "…")
                                        .font(.title3.weight(.semibold))
                                    Text("测量中 · 还剩 \(measurer.secondsLeft)s")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 2)
                            } else if let manSum = measurer.lastManualSummary {
                                Text(manSum)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.pink)
                            }

                            if let s = summaryClient.summary, (s.battery != nil || s.stress != nil) {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        if let bat = s.battery {
                                            HStack(spacing: 3) {
                                                Image(systemName: "bolt.fill")
                                                    .foregroundStyle(batteryTint(bat))
                                                Text("电量 \(bat)")
                                                    .font(.subheadline.weight(.bold))
                                                    .foregroundStyle(batteryTint(bat))
                                            }
                                        }
                                        Spacer()
                                        if let st = s.stress {
                                            HStack(spacing: 3) {
                                                Image(systemName: "flame.fill")
                                                    .foregroundStyle(stressTint(st))
                                                Text("压力 \(st)")
                                                    .font(.subheadline.weight(.bold))
                                                    .foregroundStyle(stressTint(st))
                                            }
                                        }
                                        if s.vitals_status == "alert" {
                                            Text("⚠️\(s.vitals_outliers ?? 2)")
                                                .font(.caption2.weight(.bold))
                                                .foregroundStyle(.red)
                                        }
                                    }
                                    HStack(spacing: 6) {
                                        if let lvl = s.level_short, !lvl.isEmpty {
                                            Text(lvl)
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                        }
                                        if let stLvl = s.stress_level, !stLvl.isEmpty {
                                            Text("· \(stLvl)")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    if let rx = s.prescription_short, !rx.isEmpty {
                                        Text(rx)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    if let adv = s.emotion_advice, !adv.isEmpty {
                                        Text(adv)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(7)
                                .background(Color.secondary.opacity(0.16))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }

                            VStack(spacing: 4) {
                                HStack(spacing: 4) {
                                    checkinButton("😸满血", tag: "energized")
                                    checkinButton("😺正常", tag: "normal")
                                }
                                HStack(spacing: 4) {
                                    checkinButton("😿累了", tag: "tired")
                                    checkinButton("🙀头疼", tag: "headache")
                                }
                                checkinButton("😾姨妈不适", tag: "period_pain")
                                if let fb = summaryClient.bodyFeedback, !fb.isEmpty {
                                    Text(fb)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .font(.caption2)
                            .buttonStyle(.bordered)
                            .disabled(summaryClient.checkinBusy)

                            Button {
                                showWorkoutPicker = true
                            } label: {
                                Label("开始运动", systemImage: "figure.run")
                            }
                            .tint(.pink)

                            Button {
                                if measurer.measuring {
                                    Task { await measurer.cancel() }
                                } else {
                                    measurer.startManual(duration: 30)
                                }
                            } label: {
                                Label(
                                    measurer.measuring ? "停止测量 · \(measurer.secondsLeft)s" : "测一次心跳",
                                    systemImage: measurer.measuring ? "stop.circle.fill" : "waveform.path.ecg"
                                )
                            }
                            .tint(.red)
                            .disabled(liveWorkout.isActive)

                            Button {
                                showBreathing = true
                            } label: {
                                Label("呼吸引导 · 1分钟", systemImage: "wind")
                            }
                            .tint(iceLakeBlue)
                        }
                    }

                    // Page 4: 同步状态 & 权限
                    ScrollView {
                        VStack(spacing: 6) {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                                    .foregroundStyle(iceLakeBlue)
                                Text("同步 & 权限")
                                    .font(.footnote.weight(.semibold))
                            }

                            Group {
                                if let at = status.lastSuccess {
                                    Text("上次上传 \(at.formatted(date: .omitted, time: .shortened)) · \(status.lastBatchSize) 条")
                                } else {
                                    Text("还没有成功上报过")
                                }
                                if let utd = status.lastUpToDate {
                                    Text("已是最新 \(utd.formatted(date: .omitted, time: .shortened))")
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                            if let wake = status.lastBackgroundWake {
                                Text("自动醒来 \(wake.formatted(date: .omitted, time: .shortened))")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            if let f = status.lastFailure {
                                Text(f).font(.caption2).foregroundStyle(.red)
                            }

                            Button(busy ? "上报中…" : "立即上报") {
                                busy = true
                                Task {
                                    Scheduler.scheduleNext()
                                    await Scheduler.runCycle(foreground: true, force: true)
                                    await WatchSummaryClient.shared.refresh(reloadWidget: true)
                                    busy = false
                                }
                            }
                            .disabled(busy)

                            if !status.authorized {
                                Button("健康数据授权") {
                                    Task {
                                        do {
                                            try await HealthCollector.shared.requestAuthorization()
                                            status.setHealthAuthorized(true)
                                        } catch {
                                            status.note(failure: -1, message: error.localizedDescription)
                                        }
                                    }
                                }
                                .font(.footnote)
                            }

                            // 通知授权(2026-08-21 排查):启动流程里的授权请求从未弹过框,
                            // 改成用户主动点按请求;系统仍不弹就退 provisional 免弹授权
                            if status.notifAuthorized != true {
                                Button(notifLabel) {
                                    Task {
                                        let center = UNUserNotificationCenter.current()
                                        _ = try? await center.requestAuthorization(options: [.alert, .sound])
                                        var s = await center.notificationSettings()
                                        WatchLog.log("notif auth status=\(s.authorizationStatus.rawValue)")
                                        if s.authorizationStatus == .notDetermined {
                                            _ = try? await center.requestAuthorization(options: [.provisional])
                                            s = await center.notificationSettings()
                                            WatchLog.log("notif provisional status=\(s.authorizationStatus.rawValue)")
                                        }
                                        status.notifAuthorized = (s.authorizationStatus == .authorized
                                                                  || s.authorizationStatus == .provisional)
                                    }
                                }
                                .font(.footnote)
                            }
                        }
                    }
                }
                .tabViewStyle(.page)
            }
        }
        .sheet(isPresented: $showWorkoutPicker) {
            NavigationStack {
                List(LiveWorkoutManager.WorkoutPreset.allCases) { preset in
                    Button {
                        showWorkoutPicker = false
                        Task {
                            if WorkoutMeasurer.shared.measuring {
                                await WorkoutMeasurer.shared.cancel()
                            }
                            await MainActor.run {
                                liveWorkout.start(preset: preset)
                            }
                        }
                    } label: {
                        Label(preset.title, systemImage: preset.icon)
                    }
                }
                .navigationTitle("选运动类型")
            }
        }
        .sheet(isPresented: $showBreathing) {
            BreathingGuideView()
        }
        .confirmationDialog("结束本次运动？", isPresented: $showEndConfirm, titleVisibility: .visible) {
            Button("保存并结束") {
                Task { await liveWorkout.end(save: true) }
            }
            Button("放弃本次", role: .destructive) {
                Task { await liveWorkout.end(save: false) }
            }
            Button("继续练", role: .cancel) {}
        }
        .task {
            await status.refreshPermissions()
            await WatchSummaryClient.shared.refresh()
            // 前台轻轮询:app 开着时每 15 秒问一次指令。
            // 没有这个循环,后台任务先把指令标"已见"却不敢开测,
            // 就得等佩戴者重进 app 才会开始。离屏自动取消。
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if !WorkoutMeasurer.shared.measuring {
                    await Scheduler.checkCommand(foreground: true)
                }
            }
        }
    }
}
