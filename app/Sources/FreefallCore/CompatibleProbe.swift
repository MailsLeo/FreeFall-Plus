import Foundation

/// Synthetic probes only. Never include the screen, user notes, or server error bodies.
public enum CompatibleProbe {
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // A solid blue 64 × 64 PNG.
    static let image = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAAeElEQVR4nO3PUQkAIBTAwBfNeLbWEH4cwmABbrP2+brhgga0oAEtaEALGtCCBrSgAS1oQAsa0IIGtKABLWhACxrQgga0oAEtaEALGtCCBrSgAS1oQAsa0IIGtKABLWhACxrQgga0oAEtaEALGtCCBrSgAS1oQAseu3S2caUtqAEGAAAAAElFTkSuQmCC"

    static func request(_ endpoint: CompatibleEndpoint, model: String, key: String, vision: Bool = true) throws -> URLRequest {
        guard let url = URL(string: endpoint.completions) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let content: [[String: Any]] = vision ? [
            ["type": "image_url", "image_url": ["url": "data:image/png;base64," + image]],
            ["type": "text", "text": "Name the color in one word."]
        ] : [["type": "text", "text": "Reply only with the word green."]]
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "messages": [["role": "user", "content": content]],
            "temperature": 0.2, "max_tokens": 64, "stream": true, "stream_options": ["include_usage": true]
        ] as [String: Any])
        return request
    }

    static func delta(_ line: String) -> String {
        guard line.hasPrefix("data:"),
              let json = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let delta = choices.first?["delta"] as? [String: Any] else { return "" }
        return delta["content"] as? String ?? ""
    }

    static func hasContent(_ line: String) -> Bool { !delta(line).isEmpty }

    public static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 40
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    public static func status(_ code: Int) -> String {
        switch code {
        case 300...399: "拒绝跳转，请填写最终地址"
        case 401, 403: "认证或权限失败（\(code)）"
        case 404, 405: "接口或模型不存在（\(code)）"
        case 400, 422: "模型或请求格式不兼容（\(code)）"
        case 429: "额度不足或请求过多（429）"
        default: "请求失败（HTTP \(code)）"
        }
    }

    public static func list(_ endpoint: CompatibleEndpoint, key: String) async -> (ids: [String], error: String?) {
        let session = session()
        defer { session.invalidateAndCancel() }
        do {
            guard let url = URL(string: endpoint.base + "/models") else { throw URLError(.badURL) }
            var request = URLRequest(url: url, timeoutInterval: 18)
            if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard (200...299).contains(http.statusCode) else { return ([], status(http.statusCode) + "，可手填模型 ID") }
            guard data.count <= 8_000_000, let ids = try? VoiceService.models(data), !ids.isEmpty else {
                return ([], "没有可用列表，可手填模型 ID")
            }
            return (ids, nil)
        } catch { return ([], "读取列表失败，请检查网络、证书或地址") }
    }

    public static func test(_ endpoint: CompatibleEndpoint, model: String, key: String, vision: Bool = true) async -> String? {
        let session = session()
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request(endpoint, model: model, key: key, vision: vision))
            guard let http = response as? HTTPURLResponse else { return "未收到 HTTP 响应。" }
            guard (200...299).contains(http.statusCode) else { return status(http.statusCode) }
            var reply = ""
            for try await line in bytes.lines {
                reply += delta(line)
                if line.hasPrefix("data: [DONE]") || reply.count > 256 { break }
            }
            if reply.isEmpty { return "未收到 Chat Completions 流式文本" }
            let word = reply.lowercased().filter(\.isLetter)
            if vision ? ["blue", "蓝", "蓝色"].contains(word) : word == "green" { return nil }
            return "回复没有答对测试题，能力未确认"
        } catch { return "连接失败，请检查网络、地址、证书或服务是否超时。" }
    }
}
