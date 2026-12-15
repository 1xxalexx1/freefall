import Foundation

/// Minimal 16-bit PCM mono WAV encoder.
public enum WAVEncoder {
    public static func encode(samples: [Float], sampleRate: Int = 16_000) -> Data {
        let dataSize = samples.count * 2
        var d = Data()
        d.reserveCapacity(44 + dataSize)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + dataSize))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(dataSize))
        for s in samples {
            let clamped = max(-1, min(1, s))
            u16(UInt16(bitPattern: Int16((clamped * 32767).rounded())))
        }
        return d
    }
}

/// Sends a request and returns body + HTTP status. Injectable so tests need no network.
public protocol WhisperHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (data: Data, statusCode: Int)
}

public struct URLSessionWhisperTransport: WhisperHTTPTransport {
    private let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }
    public func send(_ request: URLRequest) async throws -> (data: Data, statusCode: Int) {
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// Adapter for a local whisper.cpp server (`/inference`). Audio is buffered in memory only
/// and transcribed per utterance (`utteranceEnded`) or on `finishAudio`.
public actor WhisperHTTPTranscriberEngine: SpeechTranscribing {
    public static let defaultURL = URL(string: "http://127.0.0.1:8178/inference")!

    private let url: URL
    private let transport: any WhisperHTTPTransport
    private let maxBufferedSamples: Int
    private var buffer: [Float] = []
    private var continuation: AsyncStream<TranscriptionChunk>.Continuation?

    public init(url: URL = WhisperHTTPTranscriberEngine.defaultURL,
                transport: any WhisperHTTPTransport = URLSessionWhisperTransport(),
                maxBufferedSeconds: Int = 60) {
        self.url = url
        self.transport = transport
        self.maxBufferedSamples = maxBufferedSeconds * 16_000
    }

    public func start(locale: Locale) async throws -> AsyncStream<TranscriptionChunk> {
        if continuation != nil { throw VoiceError.alreadyActive }
        let (stream, cont) = AsyncStream<TranscriptionChunk>.makeStream()
        continuation = cont
        buffer.removeAll(keepingCapacity: false)
        return stream
    }

    public func appendAudio(_ samples: [Float]) async {
        guard continuation != nil else { return }
        buffer.append(contentsOf: samples)
        if buffer.count > maxBufferedSamples { buffer.removeFirst(buffer.count - maxBufferedSamples) }
    }

    public func utteranceEnded() async { await flush() }
    public func finishAudio() async { await flush() }

    public func stop() async {
        continuation?.finish()
        continuation = nil
        wipe()
    }

    public static func makeRequest(url: URL, wav: Data, boundary: String = "freefall-\(UUID().uuidString)") -> URLRequest {
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n".utf8))
        field("response_format", "json")
        field("temperature", "0.0")
        body.append(Data("--\(boundary)--\r\n".utf8))
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        return req
    }

    public static func decodeText(_ data: Data) throws -> String {
        struct Response: Decodable { let text: String }
        return try JSONDecoder().decode(Response.self, from: data).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func flush() async {
        guard let continuation, !buffer.isEmpty else { return }
        let wav = WAVEncoder.encode(samples: buffer)
        wipe()
        do {
            let (data, status) = try await transport.send(Self.makeRequest(url: url, wav: wav))
            guard (200..<300).contains(status) else { throw VoiceError.transport("HTTP \(status)") }
            let text = try Self.decodeText(data)
            if !text.isEmpty { continuation.yield(TranscriptionChunk(text: text, isFinal: true)) }
        } catch {
            // Surface as an empty-free failure: engines have no error channel, so end the stream.
            continuation.finish()
            self.continuation = nil
        }
    }

    private func wipe() {
        for i in buffer.indices { buffer[i] = 0 }
        buffer.removeAll(keepingCapacity: false)
    }
}
