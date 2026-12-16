//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the Containerization project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

#if os(Linux)

import ContainerizationOS
import Foundation
import Glibc
import Testing

@testable import VminitdCore

struct VsockProxyTests {
    @Test func relaysBytesAcrossHalfClosedUnixSockets() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, clientRelay) = try unixConnection(at: root.appending(path: "client.sock"))
        let (server, serverRelay) = try unixConnection(at: root.appending(path: "server.sock"))
        let proxy = VsockProxy(id: "relay", action: .dial, port: 0, path: root, udsPerms: nil, udsUID: nil, udsGID: nil)

        async let relay: Void = proxy.relay(conn: clientRelay, to: serverRelay)
        // The peer reads block in poll. Keep them off the Swift executor so
        // the relay can register even when the Linux runner has one worker.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global().async {
                defer {
                    try? client.close()
                    try? server.close()
                }
                continuation.resume(
                    with: Result {
                        try Self.exchange(Data("request".utf8), from: client, to: server)
                        try Self.exchange(Data("reply".utf8), from: server, to: client)
                    })
            }
        }
        try await relay
        #expect(clientRelay.fileDescriptor == -1)
        #expect(serverRelay.fileDescriptor == -1)
    }

    private static func exchange(_ payload: Data, from writer: Socket, to reader: Socket) throws {
        try #require(writer.write(data: payload) == payload.count)
        try writer.shutdown(how: .write)
        var received = Data()
        while true {
            var event = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = unsafe poll(&event, 1, 3000)
            if ready == -1 && errno == EINTR { continue }
            try #require(ready == 1)
            var buffer = Data(count: 4096)
            do {
                let count = try reader.read(buffer: &buffer)
                received.append(buffer.prefix(count))
                try #require(received.count <= payload.count)
            } catch SocketError.closed {
                break
            }
        }
        #expect(received == payload)
    }

    @Test func rejectsRelayWhenOneSocketIsClosed() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, clientRelay) = try unixConnection(at: root.appending(path: "client.sock"))
        let (server, serverRelay) = try unixConnection(at: root.appending(path: "server.sock"))
        defer {
            try? client.close()
            try? server.close()
        }
        let proxy = VsockProxy(id: "relay", action: .dial, port: 0, path: root, udsPerms: nil, udsUID: nil, udsGID: nil)

        try serverRelay.close()
        await #expect(throws: POSIXError.self) {
            try await proxy.relay(conn: clientRelay, to: serverRelay)
        }
        #expect(clientRelay.fileDescriptor == -1)
    }

    private func unixConnection(at path: URL) throws -> (Socket, Socket) {
        let type = try UnixType(path: path.path)
        let listener = try Socket(type: type)
        defer { try? listener.close() }
        try listener.listen()
        let client = try Socket(type: type)
        try client.connect()
        return (client, try listener.accept())
    }

    @Test func currentPOSIXErrorSnapshotsErrno() {
        errno = EACCES

        let error = currentPOSIXError()
        errno = EIO

        #expect(error.code == .EACCES)
    }
}

#endif
