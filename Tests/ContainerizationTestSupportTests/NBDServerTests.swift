//===----------------------------------------------------------------------===//
// Copyright © 2026-2027 Apple Inc. and the Containerization project authors.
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

#if os(macOS)
import ContainerizationTestSupport
import Darwin
import Foundation
import Testing

struct NBDServerTests {
    private static let diskSize = 1024 * 1024

    private func makeDisk() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(component: "nbd-\(UUID().uuidString).img")
        try Data(count: Self.diskSize).write(to: url)
        return url
    }

    @Test
    func unixSocketURL() throws {
        let disk = try makeDisk()
        defer { try? FileManager.default.removeItem(at: disk) }
        let socketPath = "/tmp/nbd-\(UUID().uuidString.prefix(8)).sock"

        let server = try NBDServer(filePath: disk.path, socketPath: socketPath)
        defer { server.stop() }

        #expect(server.url == "nbd+unix:///?socket=\(socketPath)")
        #expect(FileManager.default.fileExists(atPath: socketPath))
    }

    @Test
    func tcpURLUsesBoundPort() throws {
        let disk = try makeDisk()
        defer { try? FileManager.default.removeItem(at: disk) }

        let server = try NBDServer(filePath: disk.path, port: 0)
        defer { server.stop() }

        let prefix = "nbd://127.0.0.1:"
        #expect(server.url.hasPrefix(prefix))
        let port = Int(server.url.dropFirst(prefix.count)) ?? 0
        #expect(port > 0)
    }

    private func withClient(_ body: (FileHandle) throws -> Void) throws {
        let disk = try makeDisk()
        defer { try? FileManager.default.removeItem(at: disk) }
        let server = try NBDServer(filePath: disk.path, port: 0)
        defer { server.stop() }
        let port = try #require(URL(string: server.url)?.port)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        try #require(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(result == 0)
        try expectBytes(handle, Data("NBDMAGICIHAVEOPT".utf8) + bytes(UInt16(3)))
        try body(handle)
    }

    private func bytes<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private func expectBytes(_ socket: FileHandle, _ expected: Data) throws {
        var received = Data()
        while received.count < expected.count {
            let chunk = try #require(try socket.read(upToCount: expected.count - received.count))
            try #require(!chunk.isEmpty)
            received.append(chunk)
        }
        try #require(received == expected)
    }

    private func option(_ type: UInt32, _ body: Data = Data()) -> Data {
        Data("IHAVEOPT".utf8) + bytes(type) + bytes(UInt32(body.count)) + body
    }

    private func reply(_ type: UInt32, _ code: UInt32, _ body: Data = Data()) -> Data {
        let header = bytes(UInt64(0x3_e889_0455_65a9)) + bytes(type) + bytes(code)
        return header + bytes(UInt32(body.count)) + body
    }

    private func request(_ command: UInt16, length: UInt32 = 0) -> Data {
        let header = bytes(UInt32(0x2560_9513)) + bytes(UInt16(0)) + bytes(command)
        return header + bytes(UInt64(42)) + bytes(UInt64(512)) + bytes(length)
    }

    @Test func negotiatesBlockSizeAndPersistsWrites() throws {
        try withClient { socket in
            try socket.write(contentsOf: bytes(UInt32(3)))
            let info = bytes(UInt32(0)) + bytes(UInt16(1)) + bytes(UInt16(3))
            let export = bytes(UInt16(0)) + bytes(UInt64(Self.diskSize)) + bytes(UInt16(13))
            let sizes = bytes(UInt16(3)) + bytes(UInt32(1)) + bytes(UInt32(4096)) + bytes(UInt32(131072))
            try socket.write(contentsOf: option(99, Data([1])))
            try expectBytes(socket, reply(99, 0x8000_0001))
            for type: UInt32 in [6, 7] {
                try socket.write(contentsOf: option(type, info))
                try expectBytes(socket, reply(type, 3, export) + reply(type, 3, sizes) + reply(type, 1))
            }
            let ok = bytes(UInt32(0x6744_6698)) + bytes(UInt32(0)) + bytes(UInt64(42))
            let data = Data("disk".utf8)
            try socket.write(contentsOf: request(1, length: 4))
            try socket.write(contentsOf: data)
            try expectBytes(socket, ok)
            try socket.write(contentsOf: request(3) + request(0, length: 4))
            try expectBytes(socket, ok + ok + data)
            try socket.write(contentsOf: request(99))
            try expectBytes(socket, bytes(UInt32(0x6744_6698)) + bytes(UInt32(95)) + bytes(UInt64(42)))
            try socket.write(contentsOf: request(2))
            #expect(try socket.read(upToCount: 1) == nil)
        }
    }

    @Test func legacyExportPadsTheReply() throws {
        try withClient { socket in
            try socket.write(contentsOf: bytes(UInt32(1)) + option(1, Data("disk".utf8)))
            try expectBytes(socket, bytes(UInt64(Self.diskSize)) + bytes(UInt16(13)) + Data(count: 124))
            try socket.write(contentsOf: request(2))
            #expect(try socket.read(upToCount: 1) == nil)
        }
    }

    @Test func abortEndsNegotiation() throws {
        try withClient { socket in
            try socket.write(contentsOf: bytes(UInt32(3)) + option(2, Data([0])))
            #expect(try socket.read(upToCount: 1) == nil)
        }
    }
}
#endif
