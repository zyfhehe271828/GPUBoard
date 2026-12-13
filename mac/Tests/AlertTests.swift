import Foundation
import Network

// No external requests or real credentials. Run with bash mac/test.sh.
private final class FakeTransport: URLProtocol {
    static var code = 200
    static var status = 200
    static var received = 0
    static var expectedIcon: String?
    static var expectedBody = "GPU 0、3 的利用率已连续超过 3 分钟为 0%。"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        precondition(url.absoluteString == "https://api.day.app/push")
        precondition(request.httpMethod == "POST")
        precondition(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }
                body.append(contentsOf: bytes.prefix(count))
            }
        }
        let payload = try! JSONDecoder().decode([String: String].self, from: body)
        var expected = ["device_key": "MockDeviceKey", "group": "GPUBoard",
                        "title": "显卡看板", "body": Self.expectedBody]
        expected["icon"] = Self.expectedIcon
        precondition(payload == expected)
        Self.received += 1
        let response = HTTPURLResponse(url: url, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: Data("{\"code\":\(Self.code)}".utf8))
        client!.urlProtocolDidFinishLoading(self)
    }
}

@main struct AlertTests {
    static func sample(_ time: Int, values: [Int?] = [0, 95, 10, 0], available: Bool = true,
                       age: Int = 1, connected: Bool = true) -> StatusResponse {
        let gpus = values.enumerated().map { i, value in
            """
            {"index":\(i),"uuid":"id-\(i)","util":\(value.map(String.init) ?? "null"),"busy":true,
             "used":10240,"available":\(available || i != 0)}
            """
        }.joined(separator: ",")
        let json = """
        {"connected":\(connected),"snapshot_age":\(age),"data":{"sample_time":\(time),"hostname":"host",
          "gpu_available":true,"gpus":[\(gpus)],"jobs":[{"private":"do not forward"}]}}
        """
        return try! StatusResponse.decode(Data(json.utf8))
    }

    static func main() async throws {
        var engine = AlertEngine()
        for second in stride(from: 0, through: 180, by: 5) {
            engine.update(sample(second), now: Double(second))
            engine.update(sample(second), now: Double(second + 2))
            precondition(engine.pending == nil)
        }
        engine.update(sample(185), now: 185)
        let batch = engine.pending!
        precondition(batch.indices == [0, 3])
        engine.update(sample(190), now: 190)
        precondition(engine.pending == batch, "Unacknowledged pushes must still be eligible")
        var slowResponse = engine
        slowResponse.update(sample(195, values: [8, 90, 50, 0]), now: 195)
        slowResponse.acknowledge(batch)
        precondition(slowResponse.sent.count == 1)
        engine.acknowledge(batch)
        precondition(engine.pending == nil)
        var restored = AlertEngine(sent: engine.sent)
        for second in stride(from: 195, through: 400, by: 5) {
            restored.update(sample(second), now: Double(second))
            precondition(restored.pending == nil, "A restart must not re-alert an ongoing streak")
        }
        restored.update(sample(405, values: [8, 90, 50, 0]), now: 405)
        for second in stride(from: 410, through: 595, by: 5) {
            restored.update(sample(second), now: Double(second))
        }
        precondition(restored.pending?.indices == [0])
        for interruption: StatusResponse? in [nil, sample(180, connected: false), sample(180, age: 20)] {
            var check = AlertEngine()
            for second in stride(from: 0, through: 175, by: 5) {
                check.update(sample(second), now: Double(second))
            }
            check.update(interruption, now: 180)
            check.update(sample(185), now: 185)
            precondition(check.pending == nil && check.monitor.intervals[0]?.duration == 0)
        }
        var partial = AlertEngine()
        for second in stride(from: 0, through: 185, by: 5) {
            partial.update(sample(second, values: [0, second == 95 ? nil : 0, 75, 0], available: second != 100),
                           now: Double(second))
        }
        precondition(partial.pending?.indices == [3])
        partial.update(sample(190), now: 600)
        precondition(partial.pending == nil, "Do not count Mac sleep")
        print("PASS: threshold, four GPUs, retries, acknowledgement, rearming, persistence, stale/missing data and sleep")

        let key = try BarkKey(" https://api.day.app/MockDeviceKey/测试内容?group=demo ")
        for value in ["", "https://api.day.app.evil.invalid/MockDeviceKey",
                      "curl -X GET 'https://api.day.app.evil.invalid/MockDeviceKey/title/body'",
                      "curl -X POST https://api.day.app/push -d '{\"device_key\":\"bad key\"}'",
                      "curl -X POST http://api.day.app/MockDeviceKey",
                      "curl -X POST https://api.day.app/push -d '{}'",
                      "curl -X GET 'https://api.day.app/YOUR_KEY/title/body'",
                      "curl -X GET 'https://example.org/MockDeviceKey' https://api.day.app/MockDeviceKey",
                      "curl -X GET 'https://api.day.app/MockDeviceKey;unexpected'",
                      "http://api.day.app/MockDeviceKey", "https://foo@api.day.app/MockDeviceKey", "bad key"] {
            precondition((try? BarkKey(value)) == nil)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeTransport.self]
        let service = PushService(configuration: configuration)
        for (status, code) in [(503, 200), (200, 400), (200, 200)] {
            FakeTransport.code = code
            FakeTransport.status = status
            do {
                try await service.send(.idle(batch.indices), to: key)
                precondition(status == 200 && code == 200)
            } catch AlertError.rejected(let failure) {
                precondition(failure == (status == 200 ? code : status) && failure != 200)
            }
        }
        precondition(FakeTransport.received == 3)
        let exampleInputs = [
            "MockDeviceKey",
            "https://api.day.app/MockDeviceKey",
            "curl -X GET 'https://api.day.app/MockDeviceKey/title/body?group=example&ttl=600'",
            "curl -X POST https://api.day.app/MockDeviceKey \\\n  -d \"title=title\" -d \"body=body\"",
            """
            curl -X POST https://api.day.app/push \\
              -H "Content-Type: application/json" \\
              -d '{"device_key":"MockDeviceKey","title":"title","body":"body","group":"example","ttl":600}'
            """
        ]
        for value in exampleInputs {
            try await service.send(.idle(batch.indices), to: BarkKey(value))
        }
        precondition(FakeTransport.received == 3 + exampleInputs.count)
        print("PASS: Bark key, address, GET, POST and JSON example imports")
        precondition(!NotificationIcon.isTailAddress(IPv4Address("100.63.255.255")!))
        precondition(NotificationIcon.isTailAddress(IPv4Address("100.64.0.0")!))
        precondition(NotificationIcon.isTailAddress(IPv4Address("100.127.255.255")!))
        precondition(!NotificationIcon.isTailAddress(IPv4Address("100.128.0.0")!))
        precondition(!NotificationIcon.isTailAddress(IPv4Address("192.168.0.2")!))
        let unavailable = await NotificationIcon(file: nil).prepare()
        precondition(unavailable == nil)
        let icon = URL(string: "http://100.64.0.10:18765/fan-test.png")!
        FakeTransport.expectedIcon = icon.absoluteString
        try await service.send(.idle(batch.indices), to: key, icon: icon)
        FakeTransport.expectedBody = PushService.Notice.test.body
        try await service.send(.test, to: key, icon: icon)
        FakeTransport.expectedIcon = nil
        try await service.send(.test, to: key, icon: unavailable)
        precondition(FakeTransport.received == 6 + exampleInputs.count)
        print("PASS: VPN address boundaries, idle and test icons, text-only fallback")
        print("PASS: Bark URL validation, private POST payload, HTTP failure, Bark rejection and success")
    }
}
