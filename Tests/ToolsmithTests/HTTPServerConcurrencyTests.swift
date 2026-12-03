import Foundation
import NIO
import NIOHTTP1
import Testing

@testable import Toolsmith

/// Regressions for CONCURRENCY_CRASH_REQUEST.md:
/// - Bug A: pipelined requests on one connection were executed strictly in
///   sequence (NIO pipelining assistance), so one slow server stalled the rest.
/// - Bug B: a body stream failing after the response head was written made
///   the server write a second head and trap in HTTPServerProtocolErrorHandler.
@Suite("HTTPServer concurrency + mid-stream failure")
struct HTTPServerConcurrencyTests {
    struct Boom: Error {}

    /// Raw-socket client so we control pipelining and abrupt disconnects
    /// (URLSession neither pipelines nor lets us drop mid-response).
    private func rawRequest(_ method: String, _ path: String, body: String = "") -> String {
        "\(method) \(path) HTTP/1.1\r\nHost: x\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
    }

    private func connect(_ port: Int) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(rc == 0)
        return fd
    }

    private func send(_ fd: Int32, _ s: String) {
        _ = s.withCString { Darwin.send(fd, $0, strlen($0), 0) }
    }

    /// Read until `needle` has been seen `count` times or the deadline passes.
    private func readUntil(_ fd: Int32, needle: String, count: Int, timeout: TimeInterval) -> String {
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var out = ""
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 65536)
        while Date() < deadline, out.components(separatedBy: needle).count - 1 < count {
            let n = recv(fd, &buf, buf.count, 0)
            if n == 0 { break }
            if n > 0 { out += String(decoding: buf[0..<n], as: UTF8.self) }
        }
        return out
    }

    @Test("Pipelined requests run concurrently and still answer in order", .timeLimit(.minutes(1)))
    func pipelinedRequestsRunConcurrently() async throws {
        var router = ServerRouter()
        for (path, ms) in [("/a", 1500), ("/b", 1000), ("/c", 1000)] {
            router.register(.GET, path) { _ in
                try await Task.sleep(for: .milliseconds(ms))
                return .text("done\(path)")
            }
        }
        let server = HTTPServer(router: router)
        let address = try await server.start(host: "127.0.0.1", port: 0)
        defer { Task { try? await server.stop() } }

        let fd = try connect(address.port!)
        defer { close(fd) }
        let start = Date()
        send(fd, rawRequest("GET", "/a") + rawRequest("GET", "/b") + rawRequest("GET", "/c"))
        let out = readUntil(fd, needle: "done/", count: 3, timeout: 10)
        let elapsed = Date().timeIntervalSince(start)

        // Serialized would be ~3.5s; concurrent is ~1.5s (max, not sum).
        #expect(elapsed < 2.5, "pipelined requests were serialized: \(elapsed)s")
        let a = out.range(of: "done/a"), b = out.range(of: "done/b"), c = out.range(of: "done/c")
        #expect(a != nil && b != nil && c != nil)
        if let a, let b, let c {
            #expect(a.lowerBound < b.lowerBound && b.lowerBound < c.lowerBound, "responses out of order")
        }
    }

    @Test("Stream failing after the head closes the connection instead of trapping", .timeLimit(.minutes(1)))
    func midStreamFailureDoesNotTrap() async throws {
        var router = ServerRouter()
        router.register(.GET, "/fail") { _ in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(Data(": stream-open\n\n".utf8))
                Task {
                    try? await Task.sleep(for: .milliseconds(200))
                    continuation.finish(throwing: Boom())
                }
            }
            return ServerHTTPResponse(status: .ok, headers: [("Content-Type", "text/event-stream")], body: .stream(stream))
        }
        router.register(.GET, "/status") { _ in .text("ok") }
        let server = HTTPServer(router: router)
        let address = try await server.start(host: "127.0.0.1", port: 0)
        defer { Task { try? await server.stop() } }

        for _ in 0..<3 {
            let fd = try connect(address.port!)
            send(fd, rawRequest("GET", "/fail"))
            let out = readUntil(fd, needle: "\r\n0\r\n\r\n", count: 1, timeout: 3)
            close(fd)
            #expect(out.hasPrefix("HTTP/1.1 200"))
            #expect(out.components(separatedBy: "HTTP/1.1 ").count - 1 == 1, "a second response head was written")
        }
        // Process (and server) survived: a fresh request still works.
        let (data, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(address.port!)/status")!)
        #expect(String(decoding: data, as: UTF8.self) == "ok")
    }

    @Test("Client disconnect cancels the in-flight body stream", .timeLimit(.minutes(1)))
    func disconnectCancelsStream() async throws {
        let terminated = AsyncStream<Void>.makeStream()
        var router = ServerRouter()
        router.register(.GET, "/hang") { _ in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(Data(": stream-open\n\n".utf8))
                continuation.onTermination = { _ in terminated.continuation.yield(()) }
            }
            return ServerHTTPResponse(status: .ok, headers: [("Content-Type", "text/event-stream")], body: .stream(stream))
        }
        let server = HTTPServer(router: router)
        let address = try await server.start(host: "127.0.0.1", port: 0)
        defer { Task { try? await server.stop() } }

        let fd = try connect(address.port!)
        send(fd, rawRequest("GET", "/hang"))
        _ = readUntil(fd, needle: "stream-open", count: 1, timeout: 3)
        close(fd)
        var iterator = terminated.stream.makeAsyncIterator()
        _ = await iterator.next()  // times out via .timeLimit if never cancelled
    }

    @Test("Streamable HTTP answers in-band with a JSON-RPC error when the upstream fails mid-stream")
    func upstreamFailureBecomesJSONRPCError() throws {
        let data = try #require(StreamableHTTPRoutes.errorEvent(for: .number(7), error: ChildSession.Failure.timeout))
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.hasPrefix("event: message\ndata: "))
        #expect(text.contains(#""id":7"#))
        #expect(text.contains("did not respond in time"))
    }
}
