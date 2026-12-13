import Foundation
import Security

enum AlertError: LocalizedError {
    case invalidKey, keychain(OSStatus), unavailable, rejected(Int), invalidReply

    var errorDescription: String? {
        switch self {
        case .invalidKey: return "请在 Bark 首页点「复制」右侧的下箭头，选「复制Key」，然后替换输入框里的内容。"
        case .keychain(let code): return "无法访问 Mac 钥匙串（\(code)），请允许访问后重试。"
        case .unavailable: return "无法读取本机看板，请确认 8765 端口的看板正在运行。"
        case .rejected(let code): return "Bark 返回 \(code)，请检查设备密钥或网络连接。"
        case .invalidReply: return "Bark 未确认接收，请检查网络连接。"
        }
    }
}

struct BarkKey {
    fileprivate let value: String

    init(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 8192 else { throw AlertError.invalidKey }
        // Bark's main Copy button copies a curl example. Treat it strictly as
        // data. Never execute the command, follow its URL, or forward its body.
        var input = trimmed
        if trimmed.hasPrefix("curl ") {
            let words = trimmed.split(maxSplits: 4, whereSeparator: { $0.isWhitespace })
            guard words.count >= 4, words[1] == "-X",
                  words[2] == "GET" || words[2] == "POST",
                  words[3].contains("://") else { throw AlertError.invalidKey }
            input = String(words[3]).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }
        let candidate: String
        if input.contains("://") {
            guard let url = URLComponents(string: input),
                  url.scheme?.lowercased() == "https", url.host?.lowercased() == "api.day.app",
                  url.user == nil, url.password == nil, url.port == nil || url.port == 443,
                  let key = url.path.split(separator: "/").first else { throw AlertError.invalidKey }
            if url.path == "/push", trimmed.hasPrefix("curl -X POST "),
               let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}"), start < end,
               let data = try? JSONDecoder().decode(Example.self, from: Data(trimmed[start...end].utf8)) {
                candidate = data.device_key
            } else {
                candidate = String(key)
            }
        } else {
            candidate = input
        }
        guard candidate != "YOUR_KEY",
              candidate.range(of: #"^[A-Za-z0-9_-]{6,128}\z"#, options: .regularExpression) != nil
        else { throw AlertError.invalidKey }
        value = candidate
    }

    private struct Example: Decodable { let device_key: String }
}

enum BarkKeychain {
    private static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.evannzzhang.GPUBoard.Alerts.Bark",
        kSecAttrAccount as String: "api.day.app"
    ]

    static func load() throws -> BarkKey? {
        var query = item
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw AlertError.keychain(status) }
        return try BarkKey(String(decoding: data, as: UTF8.self))
    }

    static func save(_ key: BarkKey) throws {
        let values = [kSecValueData as String: Data(key.value.utf8)]
        var status = SecItemUpdate(item as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var query = item
            query[kSecValueData as String] = values[kSecValueData as String]
            query[kSecAttrLabel as String] = "GPUBoard · Bark 推送"
            status = SecItemAdd(query as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AlertError.keychain(status) }
    }

    static func remove() throws {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AlertError.keychain(status) }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct PushService {
    private static let local = URL(string: "http://127.0.0.1:8765/api/status")!
    private static let bark = URL(string: "https://api.day.app/push")!
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 7
        configuration.timeoutIntervalForResource = 10
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    func read() async throws -> StatusResponse {
        let (data, response) = try await session.data(for: URLRequest(url: Self.local, timeoutInterval: 3))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw AlertError.unavailable }
        return try StatusResponse.decode(data)
    }

    enum Notice {
        case test
        case idle([Int])

        var body: String {
            switch self {
            case .test: return "连接测试成功。显卡利用率连续超过 3 分钟为 0% 时，将在这里提醒你。"
            case .idle(let indices):
                let numbers = indices.sorted().map(String.init).joined(separator: "、")
                return "GPU \(numbers) 的利用率已连续超过 3 分钟为 0%。"
            }
        }
    }

    func send(_ notice: Notice, to key: BarkKey, icon: URL? = nil) async throws {
        var request = URLRequest(url: Self.bark)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload = [
            "device_key": key.value, "title": "显卡看板", "body": notice.body, "group": "GPUBoard"
        ]
        payload["icon"] = icon?.absoluteString
        request.httpBody = try JSONEncoder().encode(payload)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AlertError.invalidReply }
        guard (200...299).contains(http.statusCode) else { throw AlertError.rejected(http.statusCode) }
        struct Result: Decodable { let code: Int }
        guard let result = try? JSONDecoder().decode(Result.self, from: data) else { throw AlertError.invalidReply }
        guard result.code == 200 else { throw AlertError.rejected(result.code) }
    }
}
