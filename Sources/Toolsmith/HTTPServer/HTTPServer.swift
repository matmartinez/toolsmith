import Foundation
import NIO
import NIOHTTP1

/// NIO-backed HTTP/1.1 server. Buffers each request body, dispatches
/// to a `ServerRouter`, and writes the matched handler's response.
/// Supports streaming response bodies via `ServerHTTPResponse.Body.stream`.
public final class HTTPServer: @unchecked Sendable {
    public let router: ServerRouter
    private let group: MultiThreadedEventLoopGroup
    private var channel: Channel?
    // Live accepted connections, so `stop()` can close them before the
    // event-loop group shuts down. A long-lived streaming response (SSE)
    // holds an outstanding write promise; if the group is torn down while
    // that promise is unresolved, SwiftNIO traps with "leaking promise".
    // Closing the channels first resolves those promises.
    private let connections = ConnectionRegistry()

    public init(router: ServerRouter) {
        self.router = router
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    }

    /// Bind to host:port and start serving. Returns the actual local
    /// address (with the resolved port — useful when port=0).
    public func start(host: String, port: Int) async throws -> SocketAddress {
        let router = self.router
        let connections = self.connections
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                // No pipelining assistance: it serializes every request on a
                // connection behind the previous response (head-of-line
                // blocking across servers). The aggregator orders responses
                // itself while running the handlers concurrently.
                channel.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: false).flatMap {
                    channel.pipeline.addHandler(HTTPServerRequestAggregator(router: router))
                }.always { result in
                    guard case .success = result else { return }
                    connections.track(channel)
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)

        let channel = try await bootstrap.bind(host: host, port: port).get()
        self.channel = channel
        return channel.localAddress!
    }

    public func stop() async throws {
        // Stop accepting, then close every open connection so streaming
        // responses' outstanding write promises resolve, then tear down
        // the event-loop group.
        try? await channel?.close()
        for connection in connections.all() {
            try? await connection.close()
        }
        try await group.shutdownGracefully()
    }
}

/// Thread-safe set of live child channels. Kept separate from `HTTPServer`
/// so the bootstrap's `@Sendable` initializer closure captures only this
/// (a `Sendable` reference) rather than the whole server.
private final class ConnectionRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [ObjectIdentifier: Channel] = [:]

    func track(_ channel: Channel) {
        let key = ObjectIdentifier(channel)
        lock.withLock { channels[key] = channel }
        channel.closeFuture.whenComplete { [weak self] _ in
            self?.lock.withLock { _ = self?.channels.removeValue(forKey: key) }
        }
    }

    func all() -> [Channel] {
        lock.withLock { Array(channels.values) }
    }
}

/// Per-connection handler that buffers the request head + body, then
/// hands the assembled `ServerHTTPRequest` to the router and pipes the
/// response back through the pipeline.
///
/// Concurrency model (see CONCURRENCY_CRASH_REQUEST.md):
///
/// - NIO's `HTTPServerPipelineHandler` is deliberately **not** installed.
///   It withholds request N+1 on a connection until response N has been
///   fully written, so an HTTP/1.1 client that pipelines several calls on
///   one connection got them executed strictly one after another — one
///   slow backend stalled every other server's call queued behind it.
///   Instead every request is dispatched as soon as it is read; only the
///   *writes* are chained, so responses still leave in request order as
///   HTTP/1.1 requires.
/// - Response state is tracked per connection on the event loop. Once a
///   response head is on the wire, a failure can no longer be reported with
///   a fresh `500` head (that is what tripped the
///   `HTTPServerProtocolErrorHandler` precondition and crashed the process);
///   the connection is closed instead, which is the only honest way to
///   abort a chunked body.
/// - When the peer goes away every in-flight request task on the connection
///   is cancelled, which tears down its body stream and, through the
///   backend's `onTermination`, the upstream request.
private final class HTTPServerRequestAggregator: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let router: ServerRouter
    // Everything below is confined to the channel's event loop.
    private var head: HTTPRequestHead?
    private var body: ByteBuffer?
    private var keepAlive: Bool = false
    private var writer: ResponseWriter?
    /// The task writing the most recently accepted request's response.
    /// Each new response waits on it, which preserves HTTP/1.1 ordering
    /// without serializing the backend work.
    private var lastResponse: Task<Void, Never>?
    private var inFlight: [UInt64: Task<Void, Never>] = [:]
    private var nextRequestId: UInt64 = 0

    init(router: ServerRouter) { self.router = router }

    func handlerAdded(context: ChannelHandlerContext) {
        writer = ResponseWriter(channel: context.channel)
    }

    func channelInactive(context: ChannelHandlerContext) {
        cancelInFlight()
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        cancelInFlight()
    }

    private func cancelInFlight() {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        lastResponse = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            self.head = head
            self.body = nil
            self.keepAlive = head.isKeepAlive
        case .body(var buffer):
            if self.body == nil {
                self.body = buffer
            } else {
                self.body?.writeBuffer(&buffer)
            }
        case .end:
            guard let head, let writer else { return }
            let bodyData = body.flatMap { Data($0.readableBytesView) } ?? Data()
            let request = Self.makeRequest(head: head, body: bodyData)
            self.head = nil
            self.body = nil
            let router = self.router
            let keepAlive = self.keepAlive
            let loop = context.eventLoop
            let previous = lastResponse
            let id = nextRequestId
            nextRequestId &+= 1
            let task = Task {
                // 1. Run the handler immediately — independent of any
                //    earlier request still in flight on this connection.
                let response = await Self.dispatch(request, router: router)
                // 2. Only the write waits for the previous response.
                await previous?.value
                await writer.write(response, keepAlive: keepAlive)
                loop.execute { self.finished(id) }
            }
            inFlight[id] = task
            lastResponse = task
        }
    }

    private func finished(_ id: UInt64) {
        inFlight.removeValue(forKey: id)
        if inFlight.isEmpty { lastResponse = nil }
    }

    private static func makeRequest(head: HTTPRequestHead, body: Data) -> ServerHTTPRequest {
        let method = head.method
        let pathAndQuery = head.uri
        let (path, query): (String, String?) = {
            if let q = pathAndQuery.firstIndex(of: "?") {
                return (String(pathAndQuery[..<q]), String(pathAndQuery[pathAndQuery.index(after: q)...]))
            }
            return (pathAndQuery, nil)
        }()
        var headers: [(String, String)] = []
        for header in head.headers { headers.append((header.name, header.value)) }
        return ServerHTTPRequest(method: method, path: path, query: query, headers: headers, body: body)
    }

    private static func dispatch(_ request: ServerHTTPRequest, router: ServerRouter) async -> ServerHTTPResponse {
        do {
            return try await router.dispatch(request)
        } catch {
            Logger.shared.debug("handler for \(request.method) \(request.path) threw: \(error)")
            return ServerHTTPResponse(
                status: .internalServerError,
                headers: [("Content-Type", "text/plain; charset=utf-8")],
                body: .data(Data("internal error".utf8))
            )
        }
    }
}

/// Writes responses for one connection. Owns the "is a response open on
/// the wire?" state, checked and mutated only on the event loop, so a
/// response head is never written while another response is unterminated
/// and nothing is written once the connection has been aborted.
private final class ResponseWriter: @unchecked Sendable {
    private let channel: Channel
    // Event-loop confined.
    private var responseOpen = false
    private var aborted = false

    init(channel: Channel) { self.channel = channel }

    enum WriteError: Error { case connectionGone }

    func write(_ response: ServerHTTPResponse, keepAlive: Bool) async {
        var headers = HTTPHeaders()
        for (name, value) in response.headers { headers.add(name: name, value: value) }
        var headWritten = false
        do {
            switch response.body {
            case .empty:
                if !headers.contains(name: "Content-Length") { headers.add(name: "Content-Length", value: "0") }
                try await writeHead(HTTPResponseHead(version: .http1_1, status: response.status, headers: headers))
                headWritten = true
            case .data(let data):
                if !headers.contains(name: "Content-Length") {
                    headers.add(name: "Content-Length", value: String(data.count))
                }
                try await writeHead(HTTPResponseHead(version: .http1_1, status: response.status, headers: headers))
                headWritten = true
                try await writeBody(data)
            case .stream(let stream):
                if !headers.contains(name: "Transfer-Encoding") {
                    headers.add(name: "Transfer-Encoding", value: "chunked")
                }
                try await writeHead(HTTPResponseHead(version: .http1_1, status: response.status, headers: headers))
                headWritten = true
                // Cancelling the owning task (peer went away) ends this
                // iteration, which runs the stream's onTermination and
                // releases the upstream request.
                for try await chunk in stream {
                    try Task.checkCancellation()
                    try await writeBody(chunk)
                }
                try Task.checkCancellation()
            }
            try await writeEnd(close: !keepAlive)
        } catch {
            if headWritten {
                // Mid-response failure (upstream error, timeout, peer gone).
                // A new head is illegal here; abort the connection.
                Logger.shared.debug("aborting connection mid-response: \(error)")
                await abort()
            } else {
                await writeFallbackError(keepAlive: keepAlive)
            }
        }
    }

    // MARK: - Event-loop primitives

    private func writeHead(_ head: HTTPResponseHead) async throws {
        let channel = self.channel
        try await channel.eventLoop.flatSubmit { () -> EventLoopFuture<Void> in
            guard !self.aborted, channel.isActive else {
                return channel.eventLoop.makeFailedFuture(WriteError.connectionGone)
            }
            guard !self.responseOpen else {
                // Must never happen given the per-connection write chain;
                // if it does, drop the connection rather than trap in NIO.
                Logger.shared.error("response head requested while a previous response is open; closing connection")
                self.aborted = true
                channel.close(promise: nil)
                return channel.eventLoop.makeFailedFuture(WriteError.connectionGone)
            }
            self.responseOpen = true
            return channel.writeAndFlush(HTTPServerResponsePart.head(head))
        }.get()
    }

    private func writeBody(_ data: Data) async throws {
        let channel = self.channel
        try await channel.eventLoop.flatSubmit { () -> EventLoopFuture<Void> in
            guard !self.aborted, self.responseOpen, channel.isActive else {
                return channel.eventLoop.makeFailedFuture(WriteError.connectionGone)
            }
            var buffer = channel.allocator.buffer(capacity: data.count)
            buffer.writeBytes(data)
            return channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(buffer)))
        }.get()
    }

    private func writeEnd(close: Bool) async throws {
        let channel = self.channel
        try await channel.eventLoop.flatSubmit { () -> EventLoopFuture<Void> in
            guard !self.aborted, self.responseOpen, channel.isActive else {
                return channel.eventLoop.makeFailedFuture(WriteError.connectionGone)
            }
            self.responseOpen = false
            let done = channel.writeAndFlush(HTTPServerResponsePart.end(nil))
            if close {
                self.aborted = true  // nothing may follow on this connection
                done.whenComplete { _ in channel.close(promise: nil) }
            }
            return done
        }.get()
    }

    /// 500 for a failure that happened before any byte of the response was
    /// written. Only attempted if no response is open and the peer is still
    /// there; otherwise the connection is simply closed.
    private func writeFallbackError(keepAlive: Bool) async {
        let channel = self.channel
        let future = channel.eventLoop.flatSubmit { () -> EventLoopFuture<Void> in
            guard !self.aborted, !self.responseOpen, channel.isActive else {
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "text/plain; charset=utf-8")
            headers.add(name: "Content-Length", value: "0")
            if !keepAlive { headers.add(name: "Connection", value: "close") }
            let head = HTTPResponseHead(version: .http1_1, status: .internalServerError, headers: headers)
            channel.write(HTTPServerResponsePart.head(head), promise: nil)
            let done = channel.writeAndFlush(HTTPServerResponsePart.end(nil))
            if !keepAlive {
                self.aborted = true
                done.whenComplete { _ in channel.close(promise: nil) }
            }
            return done
        }
        _ = try? await future.get()
    }

    private func abort() async {
        let channel = self.channel
        let future = channel.eventLoop.submit {
            self.aborted = true
            channel.close(promise: nil)
        }
        _ = try? await future.get()
    }
}
