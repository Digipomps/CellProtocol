// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

#if canImport(Darwin) && canImport(CryptoKit)
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import CellBase

/// HD-0530: URLSessionWebSocketTask reads frames, pongs included, only while a
/// receive is posted. The client used to post the next receive only after the
/// delegate had handled the previous message, so a delegate that held a message
/// starved ping(): the initial ping in setup then waited for its own 10 s timeout,
/// and the retirement after it joined the held delegate (a hang, seen in
/// HavenAgentD D239NativeSocketTests about once in 60 runs).
final class URLSessionLightweightWebSocketPongTests: XCTestCase {
    func testPingIsAnsweredWhileTheDelegateHoldsAMessage() async throws {
        let peer = try PongTestPeer()
        defer { peer.stop() }
        let holder = PongTestHolder()
        let client = URLSessionLightweightWebSocketClient(url: try XCTUnwrap(URL(string: "ws://127.0.0.1:\(peer.port)/bridge")))
        client.delegate = holder
        try await client.connect()

        let entered = Date().addingTimeInterval(5)
        while !holder.entered.done && Date() < entered { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(holder.entered.done, "the peer's first frame must reach the delegate, which holds it")

        // Several pings while the message is held: one lucky read must not hide the starvation.
        for round in 1...5 {
            let answered = PongTestFlag()
            let started = Date()
            let ping = Task { try await client.ping(); answered.mark() }
            let deadline = started.addingTimeInterval(5)
            while !answered.done && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
            let elapsed = Date().timeIntervalSince(started)
            XCTAssertTrue(answered.done, "ping \(round) must be answered while the delegate holds a message")
            XCTAssertLessThan(elapsed, 1, "ping \(round) took \(elapsed) s on loopback")
            guard answered.done else { ping.cancel(); break }
            try await ping.value
        }

        holder.release.complete()
        try await client.disconnect()
        XCTAssertEqual(holder.receivedTexts, [#"{"cmd":"ready","cid":0}"#])
    }
}

private final class PongTestFlag: @unchecked Sendable {
    private let lock = NSLock(); private var value = false
    func mark() { lock.withLock { value = true } }
    var done: Bool { lock.withLock { value } }
}

private final class PongTestLatch: @unchecked Sendable {
    private let lock = NSLock(); private var completed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func complete() {
        let waiting = lock.withLock { completed = true; defer { waiters = [] }; return waiters }
        waiting.forEach { $0.resume() }
    }
    func wait() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { if completed { return true }; waiters.append(continuation); return false }
            if ready { continuation.resume() }
        }
    }
}

private final class PongTestHolder: LightweightWebSocketClientDelegate, @unchecked Sendable {
    let entered = PongTestFlag(), release = PongTestLatch()
    private let lock = NSLock(); private var texts: [String] = []
    var receivedTexts: [String] { lock.withLock { texts } }
    func clientDidConnect(_ client: any LightweightWebSocketClient) async {}
    func clientDidDisconnect(_ client: any LightweightWebSocketClient, error: Error?) async {}
    func client(_ client: any LightweightWebSocketClient, didReceive text: String) async {
        lock.withLock { texts.append(text) }
        entered.mark()
        await release.wait()
    }
    func client(_ client: any LightweightWebSocketClient, didReceive data: Data) async {}
    func client(_ client: any LightweightWebSocketClient, didReceive error: Error) async {}
}

/// A loopback WebSocket peer: completes the handshake, sends one text frame at
/// once, answers every ping with a pong and a close with a close.
private final class PongTestPeer: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private let thread: Thread

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && listen(fd, 1) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { close(fd); throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
        listener = fd
        thread = Thread { PongTestPeer.serve(fd) }
        thread.start()
    }

    func stop() { shutdown(listener, SHUT_RDWR); close(listener) }

    private static func serve(_ listener: Int32) {
        let connection = accept(listener, nil, nil)
        guard connection >= 0 else { return }
        defer { close(connection) }
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var request = Data()
        while request.range(of: Data("\r\n\r\n".utf8)) == nil {
            guard let chunk = read(connection, upTo: 4096) else { return }
            request.append(chunk)
        }
        let key = String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("sec-websocket-key:") }?
            .split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? ""
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        write(connection, Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8))
        let ready = Data(#"{"cmd":"ready","cid":0}"#.utf8)
        write(connection, Data([0x81, UInt8(ready.count)]) + ready)
        while let header = exact(connection, 2) {
            let opcode = header[0] & 0x0f, masked = header[1] & 0x80 != 0
            var count = Int(header[1] & 0x7f)
            if count == 126 { guard let n = exact(connection, 2) else { return }; count = Int(n[0]) << 8 | Int(n[1]) }
            if count == 127 { return }
            let mask = masked ? exact(connection, 4) : Data()
            guard let mask, var payload = exact(connection, count) else { return }
            if masked { for i in payload.indices { payload[i] ^= mask[mask.startIndex + (i - payload.startIndex) % 4] } }
            if opcode == 0x9 { write(connection, Data([0x8a, UInt8(payload.count)]) + payload) }
            if opcode == 0x8 { write(connection, Data([0x88, 0])); return }
        }
    }

    private static func read(_ fd: Int32, upTo count: Int) -> Data? {
        var buffer = [UInt8](repeating: 0, count: count)
        let n = Darwin.read(fd, &buffer, count)
        return n > 0 ? Data(buffer[0..<n]) : nil
    }

    private static func exact(_ fd: Int32, _ count: Int) -> Data? {
        var data = Data()
        while data.count < count {
            guard let chunk = read(fd, upTo: count - data.count) else { return nil }
            data.append(chunk)
        }
        return data
    }

    private static func write(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n <= 0 { return }
                offset += n
            }
        }
    }
}
#endif
