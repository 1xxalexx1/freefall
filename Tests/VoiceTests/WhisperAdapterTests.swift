import XCTest
@testable import Voice

private actor MockWhisperTransport: WhisperHTTPTransport {
    private(set) var requests: [URLRequest] = []
    private var nextResponse: (data: Data, statusCode: Int)

    init(responseBody: String, statusCode: Int = 200) {
        self.nextResponse = (Data(responseBody.utf8), statusCode)
    }

    func send(_ request: URLRequest) async throws -> (data: Data, statusCode: Int) {
        requests.append(request)
        return nextResponse
    }
}

final class WhisperAdapterTests: XCTestCase {
    private func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    func testWAVEncoderProducesValidPCMHeaderAndSamples() {
        let samples: [Float] = [0.0, 0.5, -0.5, 1.5, -1.5]
        let wav = WAVEncoder.encode(samples: samples, sampleRate: 16_000)

        XCTAssertEqual(wav.count, 44 + samples.count * 2)

        // RIFF header
        XCTAssertEqual(String(data: wav.subdata(in: 0..<4), encoding: .ascii), "RIFF")
        XCTAssertEqual(readUInt32LE(wav, offset: 4), UInt32(36 + samples.count * 2))
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")

        // fmt chunk
        XCTAssertEqual(String(data: wav.subdata(in: 12..<16), encoding: .ascii), "fmt ")
        XCTAssertEqual(readUInt32LE(wav, offset: 16), 16) // PCM fmt chunk size
        XCTAssertEqual(readUInt16LE(wav, offset: 20), 1)  // PCM audio format
        XCTAssertEqual(readUInt16LE(wav, offset: 22), 1)  // mono
        XCTAssertEqual(readUInt32LE(wav, offset: 24), 16_000) // sample rate
        XCTAssertEqual(readUInt32LE(wav, offset: 28), 32_000) // byte rate (16000 * 1 * 2)
        XCTAssertEqual(readUInt16LE(wav, offset: 32), 2)  // block align
        XCTAssertEqual(readUInt16LE(wav, offset: 34), 16) // bits per sample

        // data chunk
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")
        XCTAssertEqual(readUInt32LE(wav, offset: 40), UInt32(samples.count * 2))

        // Encoded PCM values (including clamping of 1.5 / -1.5)
        let s0 = Int16(bitPattern: readUInt16LE(wav, offset: 44))
        let s1 = Int16(bitPattern: readUInt16LE(wav, offset: 46))
        let s2 = Int16(bitPattern: readUInt16LE(wav, offset: 48))
        let s3 = Int16(bitPattern: readUInt16LE(wav, offset: 50))
        let s4 = Int16(bitPattern: readUInt16LE(wav, offset: 52))
        XCTAssertEqual(s0, 0)
        XCTAssertEqual(s1, 16384)
        XCTAssertEqual(s2, -16384)
        XCTAssertEqual(s3, 32767)
        XCTAssertEqual(s4, -32767)
    }

    func testMakeRequestBuildsMultipartWAVPayload() {
        let wav = WAVEncoder.encode(samples: [0.1, -0.1])
        let request = WhisperHTTPTranscriberEngine.makeRequest(
            url: WhisperHTTPTranscriberEngine.defaultURL,
            wav: wav,
            boundary: "test-boundary"
        )

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url, WhisperHTTPTranscriberEngine.defaultURL)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "multipart/form-data; boundary=test-boundary")

        let body = request.httpBody ?? Data()
        XCTAssertNotNil(body.range(of: Data("filename=\"audio.wav\"".utf8)))
        XCTAssertNotNil(body.range(of: Data("Content-Type: audio/wav".utf8)))
        XCTAssertNotNil(body.range(of: wav))
        XCTAssertNotNil(body.range(of: Data("name=\"response_format\"\r\n\r\njson".utf8)))
        XCTAssertNotNil(body.range(of: Data("name=\"temperature\"\r\n\r\n0.0".utf8)))
        XCTAssertNotNil(body.range(of: Data("--test-boundary--".utf8)))
    }

    func testMockTransportTranscodesAndDecodesResponse() async throws {
        let transport = MockWhisperTransport(responseBody: #"{"text": "  open terminal now \n"}"#)
        let engine = WhisperHTTPTranscriberEngine(transport: transport)

        let stream = try await engine.start(locale: Locale(identifier: "en-US"))
        await engine.appendAudio([0.0, 0.25, -0.25, 0.5])
        await engine.utteranceEnded()
        await engine.stop()

        var chunks: [TranscriptionChunk] = []
        for await chunk in stream {
            chunks.append(chunk)
        }

        let requests = await transport.requests
        XCTAssertEqual(chunks, [TranscriptionChunk(text: "open terminal now", isFinal: true)])
        XCTAssertEqual(requests.count, 1)
        let body = requests[0].httpBody ?? Data()
        XCTAssertNotNil(body.range(of: Data("RIFF".utf8)))
        XCTAssertNotNil(body.range(of: Data("WAVE".utf8)))
    }

    func testHTTPFailureFinishesStreamWithoutCrashing() async throws {
        let transport = MockWhisperTransport(responseBody: "internal error", statusCode: 500)
        let engine = WhisperHTTPTranscriberEngine(transport: transport)

        let stream = try await engine.start(locale: Locale(identifier: "en-US"))
        await engine.appendAudio([0.2, -0.2])
        await engine.finishAudio()

        var chunks: [TranscriptionChunk] = []
        for await chunk in stream {
            chunks.append(chunk)
        }
        let requests = await transport.requests
        XCTAssertTrue(chunks.isEmpty)
        XCTAssertEqual(requests.count, 1)
    }
}
