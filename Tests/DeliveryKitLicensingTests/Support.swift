import CryptoKit
import Foundation
@testable import DeliveryKitLicensing

/// A clock the test moves by hand.
final class TestClock: LicenseClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    func now() -> Date { lock.withLock { current } }
    func set(_ date: Date) { lock.withLock { current = date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}

/// A workspace signing key, standing in for DeliveryKit's.
struct TestSigner {
    let privateKey = Curve25519.Signing.PrivateKey()
    var publicKeyBase64: String { privateKey.publicKey.rawRepresentation.base64EncodedString() }

    func license(
        typ: String = "license",
        app: String = Fixture.appID,
        deviceID: String = Fixture.deviceID,
        sub: String = "01activation",
        iat: Date,
        exp: Date,
        temporary: Bool = false
    ) -> String {
        let claims: [String: Any] = [
            "v": 1, "typ": typ, "temporary": temporary, "app": app, "sub": sub,
            "dev": DeviceIdentity.deviceHash(appID: app, deviceID: deviceID),
            "iat": Int(iat.timeIntervalSince1970), "exp": Int(exp.timeIntervalSince1970),
        ]
        let body = Base64URL.encode(try! JSONSerialization.data(withJSONObject: claims))
        let signature = try! privateKey.signature(for: Data(body.utf8))
        return body + "." + Base64URL.encode(signature)
    }
}

enum Fixture {
    static let appID = "01m7f3qkwqsc2rfma0rym67jz7"
    static let apiURL = URL(string: "https://deliverykit.test/api/apps/your-studio/\(appID)")!
    static let deviceID = "device-0123456789"
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let day: TimeInterval = 86_400
}

/// A canned HTTP answer.
struct StubResponse: Sendable {
    var status: Int
    var json: String = "{}"
    var headers: [String: String] = [:]
    var error: URLError.Code?
    var gate: StubReplyGate?

    static func ok(_ json: String) -> StubResponse { .init(status: 200, json: json) }
    static func status(_ status: Int, _ json: String = "{}", headers: [String: String] = [:]) -> StubResponse {
        .init(status: status, json: json, headers: headers)
    }
    static func offline() -> StubResponse { .init(status: 0, error: .notConnectedToInternet) }
}

/// Lets a test hold an HTTP response without blocking the session or racing a timer.
final class StubReplyGate: @unchecked Sendable {
    private let lock = NSLock()
    private let parked = AsyncStream<Void>.makeStream()
    private var reply: (@Sendable () -> Void)?

    func hold(_ reply: @escaping @Sendable () -> Void) {
        lock.withLock { self.reply = reply }
        parked.continuation.yield(())
        parked.continuation.finish()
    }

    func waitUntilParked() async {
        var events = parked.stream.makeAsyncIterator()
        _ = await events.next()
    }

    func release() {
        let send = lock.withLock {
            let send = reply
            reply = nil
            return send
        }
        send?()
    }
}

/// A request the stub received.
struct RecordedRequest: Sendable {
    let method: String
    let path: String
    let body: [String: String]
    let headers: [String: String]
}

/// Answers every request on one session with a handler, and records what it was asked.
final class StubServer: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: @Sendable (RecordedRequest) -> StubResponse
    private var recorded: [RecordedRequest] = []
    let id = UUID().uuidString
    let session: URLSession

    init(_ handler: @escaping @Sendable (RecordedRequest) -> StubResponse = { _ in .status(500) }) {
        self.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        configuration.httpAdditionalHeaders = [StubURLProtocol.header: id]
        session = URLSession(configuration: configuration)
        StubURLProtocol.register(self)
    }

    deinit { StubURLProtocol.unregister(id) }

    func respond(_ handler: @escaping @Sendable (RecordedRequest) -> StubResponse) {
        lock.withLock { self.handler = handler }
    }

    var requests: [RecordedRequest] { lock.withLock { recorded } }

    func answer(_ request: RecordedRequest) -> StubResponse {
        lock.withLock {
            recorded.append(request)
            return handler
        }(request)
    }
}

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    static let header = "X-Stub-Server"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: StubServer] = [:]

    static func register(_ server: StubServer) { lock.withLock { servers[server.id] = server } }
    static func unregister(_ id: String) { _ = lock.withLock { servers.removeValue(forKey: id) } }
    private static func server(_ id: String?) -> StubServer? { lock.withLock { id.flatMap { servers[$0] } } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let server = Self.server(request.value(forHTTPHeaderField: Self.header)), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        var bodyData = request.httpBody
        if bodyData == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            stream.close()
            bodyData = data
        }
        let body = bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]
        let recorded = RecordedRequest(
            method: request.httpMethod ?? "GET",
            path: url.path.replacingOccurrences(of: Fixture.apiURL.path + "/", with: ""),
            body: body,
            headers: request.allHTTPHeaderFields ?? [:]
        )
        let answer = server.answer(recorded)
        let send: @Sendable () -> Void = { [self] in
            if let error = answer.error {
                client?.urlProtocol(self, didFailWithError: URLError(error))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(answer.json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        if let gate = answer.gate { gate.hold(send) } else { send() }
    }

    override func stopLoading() {}
}

/// Everything a test needs: a manager wired to a stub server, in-memory storage and a hand-moved clock.
@MainActor
struct Harness {
    let key: TestSigner
    let server: StubServer
    let storage: InMemoryStorage
    let clock: TestClock
    let manager: LicenseManager

    init(
        storage: InMemoryStorage = InMemoryStorage([StorageKey.deviceID: Fixture.deviceID]),
        clock: TestClock = TestClock(Fixture.start),
        retryPolicy: RetryPolicy = RetryPolicy(random: { _ in 1.0 }),
        key: TestSigner = TestSigner(),
        legacyLicense: LegacyLicense? = nil
    ) throws {
        self.key = key
        server = StubServer()
        self.storage = storage
        self.clock = clock
        manager = try LicenseManager(
            configuration: LicenseConfiguration(
                apiURL: Fixture.apiURL,
                publicKey: key.publicKeyBase64,
                buildVersion: "48",
                deviceName: "Test Mac",
                legacyLicense: legacyLicense,
                session: server.session,
                retryPolicy: retryPolicy
            ),
            storage: storage,
            clock: clock
        )
    }

    /// A license signed now by the test clock, lasting `days`.
    func license(typ: String = "license", days: Double = 45, issued: Date? = nil) -> String {
        let iat = issued ?? clock.now()
        return key.license(typ: typ, iat: iat, exp: iat + days * Fixture.day)
    }

    func licenseJSON(typ: String = "license", days: Double = 45, issued: Date? = nil) -> String {
        #"{"license":"\#(license(typ: typ, days: days, issued: issued))","expires_at":"2027-01-06T18:20:11+00:00"}"#
    }

    /// Stores a license as if it had been activated earlier.
    func install(typ: String = "license", days: Double = 45, issued: Date? = nil) {
        let token = license(typ: typ, days: days, issued: issued)
        storage.write(token, for: StorageKey.license)
        storage.write(String((issued ?? clock.now()).timeIntervalSince1970), for: StorageKey.lastSeen)
        manager.evaluate()
    }
}
