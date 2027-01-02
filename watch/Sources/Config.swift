import Foundation

enum Config {
    private static func endpointURL(infoKey: String, pathSuffix: String, fallback: String) -> URL {
        if let raw = Bundle.main.object(forInfoDictionaryKey: infoKey) as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !trimmed.hasPrefix("$("),
               let base = URL(string: trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed) {
                return base.appendingPathComponent(pathSuffix)
            }
        }
        return URL(string: fallback)!
    }

    static let lanEndpoint = endpointURL(
        infoKey: "WATCH_LAN_BASE",
        pathSuffix: "api/health/watch",
        fallback: "http://127.0.0.1:8080/api/health/watch"
    )
    // 出门主力通道（国内高速中转，CF 降为第三兜底）；域名均由 CI 从 Secrets 注入
    static let cnEndpoint = endpointURL(
        infoKey: "WATCH_CN_BASE",
        pathSuffix: "api/health/watch",
        fallback: "http://127.0.0.1:8080/api/health/watch"
    )
    static let cfEndpoint = endpointURL(
        infoKey: "WATCH_CF_BASE",
        pathSuffix: "api/health/watch",
        fallback: "http://127.0.0.1:8080/api/health/watch"
    )
    static let source = "aion_watch"
    // token 走构建注入（2026-08-19）：仓库转 public 前轮换，明文不再进源码。
    // Info.plist 的 WATCH_HEALTH_TOKEN 由 CI 用 GitHub Secrets 经 $(WATCH_HEALTH_TOKEN) 注入。
    static let token = Bundle.main.object(forInfoDictionaryKey: "WATCH_HEALTH_TOKEN") as? String ?? ""

    /// 当前端点：LAN 优先；出门走国内高速中转，不可达再切 CF 兜底；回家每 3 分钟回探 LAN
    static var endpoint: URL {
        EndpointSelector.shared.current
    }
}

/// 端点回退状态机（2026-08-24；2026-12-21 持久化；2026-12-24 接入国内中转三端自动切换）：
/// - 请求失败 → 按优先级依次探测其余端点（GET /command，4s 超时），可达即切换并持久化；
/// - 外网期间每 3 分钟回探 LAN（回家切回内网）；在 CF 兜底时顺带回探国内中转。
final class EndpointSelector: @unchecked Sendable {
    static let shared = EndpointSelector()

    private static let modeKey = "net.endpointMode"
    private let lock = NSLock()
    private var _current: URL
    private var lastLanProbeAt: Date = .distantPast
    private let lanProbeInterval: TimeInterval = 180   // 回家 3 分钟切回（2026-09-03，原 600 太钝）

    private init() {
        let mode = UserDefaults.standard.string(forKey: Self.modeKey)
        switch mode {
        case "cf":
            _current = Config.cfEndpoint
        case "cn", "tunnel":
            _current = Config.cnEndpoint
        default:
            _current = Config.lanEndpoint
        }
    }

    var current: URL {
        lock.lock(); defer { lock.unlock() }
        return _current
    }

    /// 失败时调用：按优先级探其余端点，可达则切换，返回切换后的端点
    func noteFailure() async -> URL {
        let candidates = fallbackCandidates(excluding: current)
        for cand in candidates {
            if await Self.reachable(cand) {
                set(cand)
                return cand
            }
        }
        return current
    }

    /// 成功时调用：外网期间定期回探 LAN（回家自动切回），CF 兜底时也尝试回切国内中转
    func noteSuccess() {
        guard shouldProbeBetterRoute() else { return }
        let cur = current
        Task {
            if await Self.reachable(Config.lanEndpoint) {
                set(Config.lanEndpoint)
            } else if cur == Config.cfEndpoint, await Self.reachable(Config.cnEndpoint) {
                set(Config.cnEndpoint)
            }
        }
    }

    private func shouldProbeBetterRoute() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard _current != Config.lanEndpoint else { return false }
        let now = Date()
        guard now.timeIntervalSince(lastLanProbeAt) >= lanProbeInterval else { return false }
        lastLanProbeAt = now
        return true
    }

    private func fallbackCandidates(excluding cur: URL) -> [URL] {
        [Config.lanEndpoint, Config.cnEndpoint, Config.cfEndpoint].filter { $0 != cur }
    }

    private func set(_ url: URL) {
        lock.lock()
        guard _current != url else {
            lock.unlock()
            return
        }
        _current = url
        let mode: String
        if url == Config.cnEndpoint {
            mode = "cn"
        } else if url == Config.cfEndpoint {
            mode = "cf"
        } else {
            mode = "lan"
        }
        UserDefaults.standard.set(mode, forKey: Self.modeKey)
        lock.unlock()
        WatchLog.log("endpoint switch to \(url.host ?? "?")")
    }

    /// GET /command：既有端点恒 200，最轻的存活探针（隧道上过 access_gate，认 X-Health-Token）
    private static func reachable(_ url: URL) async -> Bool {
        var req = URLRequest(url: url.appendingPathComponent("command"))
        req.httpMethod = "GET"
        req.setValue(Config.token, forHTTPHeaderField: "X-Health-Token")
        req.timeoutInterval = 4
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }
}
