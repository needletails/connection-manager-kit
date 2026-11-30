//
//  WebSocketUpgradeCheckTests.swift
//  connection-manager-kit
//
//  `WebSocketUpgradeConfig.acceptUpgrade` lets a server inspect the HTTP upgrade
//  request (for example its `Origin`) and refuse it before any WebSocket exists.
//

import Testing
import NIOCore
import NIOHTTP1
import NIOConcurrencyHelpers
import NIOWebSocket
@testable import ConnectionManagerKit

/// Collects every byte the server sends to a raw client, as text.
private final class ResponseRecorder: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer
    private let received = NIOLockedValueBox("")

    var text: String { received.withLockedValue { $0 } }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        let chunk = buffer.readString(length: buffer.readableBytes) ?? ""
        received.withLockedValue { $0 += chunk }
    }
}

/// A well-formed WebSocket upgrade request from `origin`.
private func upgradeRequest(origin: String) -> ByteBuffer {
    var request = ByteBuffer()
    request.writeString(
        "GET /chat HTTP/1.1\r\n" +
        "Host: 127.0.0.1\r\n" +
        "Upgrade: websocket\r\n" +
        "Connection: Upgrade\r\n" +
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" +
        "Sec-WebSocket-Version: 13\r\n" +
        "Origin: \(origin)\r\n\r\n")
    return request
}

@Suite(.serialized)
struct WebSocketUpgradeCheckTests {
    static let allowedOrigin = "https://chat.example"

    /// A listener that accepts only `allowedOrigin` and records every Origin it was asked about.
    private func startCheckedListener() async throws -> (
        listener: ConnectionListener<WebSocketFrame, WebSocketFrame>,
        delegate: RecordingConnectionDelegate<WebSocketFrame, WebSocketFrame>,
        seenOrigins: NIOLockedValueBox<[String]>,
        port: Int,
        task: Task<Void, Error>
    ) {
        let seenOrigins = NIOLockedValueBox<[String]>([])
        let configuration = WebSocketUpgradeConfig(acceptUpgrade: { head in
            let origin = head.headers.first(name: "Origin") ?? ""
            seenOrigins.withLockedValue { $0.append(origin) }
            return origin == Self.allowedOrigin
        })
        let listener = ConnectionListener<WebSocketFrame, WebSocketFrame>()
        let delegate = RecordingConnectionDelegate<WebSocketFrame, WebSocketFrame>(listener: listener)
        let (port, task) = try await startWSListener(
            listener, delegate: delegate, listenerDelegate: WSListenerDelegation(),
            websocketConfiguration: configuration)
        return (listener, delegate, seenOrigins, port, task)
    }

    @Test("A refused upgrade gets 403 and is never switched to WebSocket: the connection closes and no child channel appears")
    func refusedUpgrade() async throws {
        let server = try await startCheckedListener()
        let recorder = ResponseRecorder()
        let client = try await connectRaw(host: "127.0.0.1", port: server.port, handlers: { [recorder] })
        try await client.writeAndFlush(upgradeRequest(origin: "https://evil.example"))

        #expect(await completes(within: .seconds(5)) { try? await client.closeFuture.getAbandoningOnCancel() },
                "the server must close a refused upgrade")
        #expect(!recorder.text.hasPrefix("HTTP/1.1 101"), "a refused upgrade must not switch protocols: \(recorder.text)")
        #expect(recorder.text.hasPrefix("HTTP/1.1 403"), "a refused upgrade is forbidden, not a plain HTTP request: \(recorder.text)")
        #expect(server.seenOrigins.withLockedValue { $0 } == ["https://evil.example"])
        #expect(server.delegate.initializedIDs.isEmpty, "a refused upgrade must never surface as a child channel")

        await stopListener(server.listener, task: server.task)
    }

    @Test("A plain HTTP request to a checked listener still gets 426 and never reaches the check")
    func plainHTTPStillGets426() async throws {
        let server = try await startCheckedListener()
        let recorder = ResponseRecorder()
        let client = try await connectRaw(host: "127.0.0.1", port: server.port, handlers: { [recorder] })
        var request = ByteBuffer()
        request.writeString("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        try await client.writeAndFlush(request)

        #expect(await completes(within: .seconds(5)) { try? await client.closeFuture.getAbandoningOnCancel() },
                "the server must close a plain HTTP connection")
        #expect(recorder.text.hasPrefix("HTTP/1.1 426"), "got: \(recorder.text)")
        #expect(server.seenOrigins.withLockedValue { $0 }.isEmpty, "a request without an upgrade never reaches acceptUpgrade")

        await stopListener(server.listener, task: server.task)
    }

    @Test("An accepted upgrade switches protocols and surfaces one child channel")
    func acceptedUpgrade() async throws {
        let server = try await startCheckedListener()
        let recorder = ResponseRecorder()
        let client = try await connectRaw(host: "127.0.0.1", port: server.port, handlers: { [recorder] })
        try await client.writeAndFlush(upgradeRequest(origin: Self.allowedOrigin))

        #expect(await waitUntil { recorder.text.hasPrefix("HTTP/1.1 101") }, "got: \(recorder.text)")
        #expect(await waitUntil { server.delegate.initializedIDs.count == 1 })
        #expect(server.seenOrigins.withLockedValue { $0 } == [Self.allowedOrigin])

        try? await client.close()
        await stopListener(server.listener, task: server.task)
    }

    @Test("The listener keeps working after refusals and still accepts a good client")
    func listenerSurvivesRefusals() async throws {
        let server = try await startCheckedListener()
        for _ in 1...3 {
            let client = try await connectRaw(host: "127.0.0.1", port: server.port)
            try await client.writeAndFlush(upgradeRequest(origin: "https://evil.example"))
            _ = await completes(within: .seconds(5)) { try? await client.closeFuture.getAbandoningOnCancel() }
        }
        let recorder = ResponseRecorder()
        let good = try await connectRaw(host: "127.0.0.1", port: server.port, handlers: { [recorder] })
        try await good.writeAndFlush(upgradeRequest(origin: Self.allowedOrigin))
        #expect(await waitUntil { recorder.text.hasPrefix("HTTP/1.1 101") }, "got: \(recorder.text)")
        #expect(await waitUntil { server.delegate.initializedIDs.count == 1 })

        try? await good.close()
        await stopListener(server.listener, task: server.task)
    }
}
