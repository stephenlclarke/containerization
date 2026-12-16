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
