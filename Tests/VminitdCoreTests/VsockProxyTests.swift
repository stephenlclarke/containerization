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
    @Test func relaysUnixSocketsInBothDirectionsBeforeEOF() async throws {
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

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await proxy.relay(conn: clientRelay, to: serverRelay)
            }

            do {
                try exchange(Data("request".utf8), from: client, to: server)
                try exchange(Data("reply".utf8), from: server, to: client)
            } catch {
                try? client.close()
                try? server.close()
                throw error
            }
            try client.close()
            try server.close()
            try await group.waitForAll()
        }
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

    private func exchange(_ payload: Data, from writer: Socket, to reader: Socket) throws {
        try #require(writer.write(data: payload) == payload.count)
        var received = Data()
        while received.count < payload.count {
            var event = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            unsafe try #require(poll(&event, 1, 3000) == 1)
            var buffer = Data(count: payload.count - received.count)
            let count = try reader.read(buffer: &buffer)
            try #require(count > 0)
            received.append(buffer.prefix(count))
        }
        #expect(received == payload)
    }

    @Test func currentPOSIXErrorSnapshotsErrno() {
        errno = EACCES

        let error = currentPOSIXError()
        errno = EIO

        #expect(error.code == .EACCES)
    }
}

#endif
