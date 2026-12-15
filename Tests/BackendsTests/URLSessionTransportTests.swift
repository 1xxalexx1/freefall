import XCTest
@testable import Backends
import FreefallCore

/// Serves canned bytes through a real URLSession without touching the network.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var chunks: [Data] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let resp = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        for c in Self.chunks { client?.urlProtocol(self, didLoad: c) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class URLSessionTransportTests: XCTestCase {
    private func transport() -> URLSessionStreamingTransport {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubProtocol.self]
        return URLSessionStreamingTransport(session: URLSession(configuration: cfg))
    }

    func testLinesKeepBlankSeparatorsStripCRAndSplitAcrossChunks() async throws {
        StubProtocol.status = 200
        StubProtocol.chunks = [Data("data: one\r\n\r\nda".utf8), Data("ta: tw".utf8), Data("o\n\ndata: [DONE]\n\n".utf8)]
        let (status, stream) = try await transport().stream(URLRequest(url: URL(string: "https://example.invalid/x")!))
        XCTAssertEqual(status, 200)
        var got: [String] = []
        for try await l in stream { got.append(l) }
        XCTAssertEqual(got, ["data: one", "", "data: two", "", "data: [DONE]", ""])
        var p = SSEParser()
        XCTAssertEqual(got.flatMap { p.feedLine($0) }.map(\.data), ["one", "two", "[DONE]"])
    }

    func testNon2xxStatusIsReportedWithBodyLines() async throws {
        StubProtocol.status = 429
        StubProtocol.chunks = [Data(#"{"error":"slow down"}"#.utf8)]
        let (status, stream) = try await transport().stream(URLRequest(url: URL(string: "https://example.invalid/x")!))
        XCTAssertEqual(status, 429)
        var got: [String] = []
        for try await l in stream { got.append(l) }
        XCTAssertEqual(got, [#"{"error":"slow down"}"#])
    }

    func testEndToEndBackendOverURLSessionTransport() async throws {
        StubProtocol.status = 200
        StubProtocol.chunks = [Data(Samples.openAIStop.utf8)]
        let backend = DirectAPIBackend(
            id: "e2e", provider: .openAICompatible(baseURL: URL(string: "http://localhost:11434/v1")!),
            model: "m", transport: transport(), keys: APIKeyResolver(store: nil, environment: [:]))
        try await backend.startSession(config: sessionConfig(model: "m"))
        let sink = EventSink()
        let r = try await send(backend, TurnInput(text: "hi"), sink: sink)
        XCTAssertEqual(r.stopReason, .endTurn)
        let text = await sink.text
        XCTAssertEqual(text, "All set.")
    }
}
