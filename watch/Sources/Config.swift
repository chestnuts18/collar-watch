import Foundation

enum Config {
    static let lanEndpoint = URL(string: "http://192.168.3.218:8080/api/health/watch")!
    // 出门通道（2026-08-24）：Cloudflare Tunnel，X-Health-Token 走既有通道，过 access_gate
    static let tunnelEndpoint = URL(string: "https://api-5d158ee9.kuriyu.love/api/health/watch")!
    static let source = "aion_watch"
    // token 走构建注入（2026-08-19）：仓库转 public 前轮换，明文不再进源码。
    // Info.plist 的 WATCH_HEALTH_TOKEN 由 CI 用 GitHub Secrets 经 $(WATCH_HEALTH_TOKEN) 注入。
    static let token = Bundle.main.object(forInfoDictionaryKey: "WATCH_HEALTH_TOKEN") as? String ?? ""

    /// 当前端点：LAN 优先；LAN 失败切隧道；隧道期间每 10 分钟回探 LAN（回家自动切回）
    static var endpoint: URL {
        EndpointSelector.shared.current
    }
}

/// 端点回退状态机（2026-08-24；2026-12-21 持久化当前端点）：
/// - 请求失败 → 立即探另一端（GET /command 轻量探测，4s 超时），可达即切换并持久化；
/// - 隧道上成功 → 每 3 分钟回探一次 LAN，通了切回（省得手表一直挂外网）。
final class EndpointSelector: @unchecked Sendable {
    static let shared = EndpointSelector()

    private static let modeKey = "net.endpointMode"
    private let lock = NSLock()
    private var _current: URL
    private var lastLanProbeAt: Date = .distantPast
    private let lanProbeInterval: TimeInterval = 180   // 回家 3 分钟切回（2026-09-03，原 600 太钝）

    private init() {
        let mode = UserDefaults.standard.string(forKey: Self.modeKey)
        _current = (mode == "tunnel") ? Config.tunnelEndpoint : Config.lanEndpoint
    }

    var current: URL {
        lock.lock(); defer { lock.unlock() }
        return _current
    }

    /// 失败时调用：探另一端，可达则切换，返回切换后的端点
    func noteFailure() async -> URL {
        let other = otherEndpoint()
        if await Self.reachable(other) {
            set(other)
        }
        return current
    }

    /// 成功时调用：隧道上定期回探 LAN（回家自动切回）
    func noteSuccess() {
        guard shouldProbeLan() else { return }
        Task {
            if await Self.reachable(Config.lanEndpoint) {
                set(Config.lanEndpoint)
            }
        }
    }

    private func shouldProbeLan() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard _current == Config.tunnelEndpoint else { return false }
        let now = Date()
        guard now.timeIntervalSince(lastLanProbeAt) >= lanProbeInterval else { return false }
        lastLanProbeAt = now
        return true
    }

    private func otherEndpoint() -> URL {
        current == Config.lanEndpoint ? Config.tunnelEndpoint : Config.lanEndpoint
    }

    private func set(_ url: URL) {
        lock.lock()
        guard _current != url else {
            lock.unlock()
            return
        }
        _current = url
        UserDefaults.standard.set(url == Config.tunnelEndpoint ? "tunnel" : "lan", forKey: Self.modeKey)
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
