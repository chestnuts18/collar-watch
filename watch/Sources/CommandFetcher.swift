import Foundation
import UserNotifications

// 按需测量指令通道。GET /command 拉服务端指令;POST /command/result 回执。
// 铁律:无指令时零动作——平时打开 app 就是普通上传界面。
enum CommandFetcher {
    struct Command: Decodable {
        let command: String?
        let command_id: String?
        let requested_at: String?
        let duration_seconds: Int?   // 测量时长由服务端下发,调时长不用重装 app
        let workout_active: Bool?    // 服务端当前是否记录着运动中状态（快捷指令/直播）
    }

    // 本地记账:执行过的指令永不重测(回执若迟到,服务端仍显示"已见",
    // 没有这道闸,重进 app 会把同一条指令再测一遍)
    private static let completedKey = "hrcmd.lastCompletedCommandID"
    static var lastCompletedID: String {
        UserDefaults.standard.string(forKey: completedKey) ?? ""
    }
    static func markCompleted(_ id: String) {
        UserDefaults.standard.set(id, forKey: completedKey)
    }

    static func fetch() async -> Command? {
        let original = Config.endpoint
        var result: (Data, URLResponse)?
        do {
            result = try await sendGetCommand(base: original, timeout: 10)
        } catch {
            // 网络层失败（出门 LAN 超时等）→ 探隧道切换端点并立即用新端点重试一次
            let switched = await EndpointSelector.shared.noteFailure()
            if switched != original {
                result = try? await sendGetCommand(base: switched, timeout: 6)
            }
        }
        guard let (data, resp) = result,
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let cmd = try? JSONDecoder().decode(Command.self, from: data) else { return nil }
        if let active = cmd.workout_active {
            Scheduler.setServerWorkoutActive(active)
        }
        guard cmd.command != nil else { return nil }
        if let cid = cmd.command_id, cid == lastCompletedID { return nil }
        return cmd
    }

    static func postResult(commandID: String, result: [String: Any]) async {
        let body: [String: Any] = ["command_id": commandID, "result": result]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return }
        let original = Config.endpoint
        if await sendPostResult(base: original, bodyData: bodyData, timeout: 15) {
            return
        }
        let switched = await EndpointSelector.shared.noteFailure()
        if switched != original {
            _ = await sendPostResult(base: switched, bodyData: bodyData, timeout: 10)
        }
    }

    private static func sendGetCommand(base: URL, timeout: TimeInterval) async throws -> (Data, URLResponse) {
        var req = URLRequest(url: base.appendingPathComponent("command"))
        req.httpMethod = "GET"
        req.setValue(Config.token, forHTTPHeaderField: "X-Health-Token")
        req.timeoutInterval = timeout
        return try await URLSession.shared.data(for: req)
    }

    private static func sendPostResult(base: URL, bodyData: Data, timeout: TimeInterval) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("command/result"))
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

    // 后台醒来撞见指令:发本地通知。点开通知=直接进 app,
    // scenePhase 变 active 后自动取指令开测。
    static func notifyPickup() {
        let content = UNMutableNotificationContent()
        content.title = "徐聿"
        content.body = "收到测量请求,点开徐聿开始。"
        content.sound = .default
        let req = UNNotificationRequest(identifier: "hrcmd-pickup",
                                        content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}
