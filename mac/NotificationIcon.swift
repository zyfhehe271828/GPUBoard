import CryptoKit
import Foundation
import Network

/// Give Bark a cacheable image URL without publishing the icon on the internet.
/// The listener is scoped to the VPN address and serves one in-memory PNG.
@MainActor
final class NotificationIcon {
    private let png: Data?
    private let route: String
    private var listener: NWListener?
    private var host: IPv4Address?
    private var expiry: Task<Void, Never>?
    private static let port: NWEndpoint.Port = 18765
    var onTransfer: (@MainActor @Sendable () -> Void)?

    init(file: URL? = Bundle.main.url(forResource: "NotificationIcon", withExtension: "png")) {
        png = file.flatMap { try? Data(contentsOf: $0) }
        let revision = SHA256.hash(data: png ?? Data()).prefix(6).map { String(format: "%02x", $0) }.joined()
        route = "/fan-\(revision).png"
    }

    nonisolated static func isTailAddress(_ address: IPv4Address) -> Bool {
        let bytes = address.rawValue
        return bytes[0] == 100 && (64...127).contains(bytes[1])
    }

    private static func tunnelAddress() -> IPv4Address? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return nil }
        defer { freeifaddrs(first) }
        var addresses = Set<IPv4Address>()
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = current?.pointee {
            current = interface.ifa_next
            guard interface.ifa_flags & UInt32(IFF_UP) != 0,
                  String(cString: interface.ifa_name).hasPrefix("utun"),
                  let raw = interface.ifa_addr, raw.pointee.sa_family == AF_INET else { continue }
            let ip = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr
            }
            if let address = withUnsafeBytes(of: ip, { IPv4Address(Data($0)) }),
               isTailAddress(address) { addresses.insert(address) }
        }
        return addresses.count == 1 ? addresses.first : nil
    }

    func stop() {
        expiry?.cancel()
        expiry = nil
        listener?.cancel()
        listener = nil
        host = nil
    }

    func prepare() async -> URL? {
        guard let png, let address = Self.tunnelAddress() else { stop(); return nil }
        if address != host || listener?.state != .ready {
            stop()
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(address), port: Self.port)
            parameters.allowLocalEndpointReuse = true
            guard let server = try? NWListener(using: parameters) else { return nil }
            server.newConnectionLimit = 24
            server.newConnectionHandler = { [route, onTransfer] connection in
                guard case .hostPort(.ipv4(let peer), _) = connection.endpoint,
                      Self.isTailAddress(peer) else { connection.cancel(); return }
                connection.start(queue: .main)
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { connection.cancel() }
                Self.receive(connection, route: route, png: png, onTransfer: peer == address ? nil : onTransfer)
            }
            server.start(queue: .main)
            host = address
            listener = server
            // A missing tunnel or a busy port must not block a text alert.
            for _ in 0..<25 {
                if server.state == .ready || Task.isCancelled { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard listener === server else { return nil }
            guard server.state == .ready, server.port == Self.port else { stop(); return nil }
        }
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(180)) } catch { return }
            self?.stop()
        }
        return URL(string: "http://\(address):\(Self.port.rawValue)\(route)")
    }

    private nonisolated static func receive(_ connection: NWConnection, route: String, png: Data,
                                            onTransfer: (@MainActor @Sendable () -> Void)?,
                                            partial: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192 - partial.count) { data, _, done, error in
            guard error == nil, let data, !data.isEmpty else { connection.cancel(); return }
            let request = partial + data
            guard request.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if done || request.count >= 8192 { connection.cancel(); return }
                receive(connection, route: route, png: png, onTransfer: onTransfer, partial: request)
                return
            }
            let first = String(decoding: request.prefix(128), as: UTF8.self).components(separatedBy: "\r\n").first
            let valid = first == "GET \(route) HTTP/1.1" || first == "GET \(route) HTTP/1.0"
            let response = valid
                ? "200 OK\r\nContent-Type: image/png\r\nCache-Control: private, max-age=31536000, immutable"
                : "404 Not Found"
            let body = valid ? png : Data()
            let header = "HTTP/1.1 \(response)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { failure in
                if valid, failure == nil, let onTransfer { Task { @MainActor in onTransfer() } }
                connection.cancel()
            })
        }
    }
}
