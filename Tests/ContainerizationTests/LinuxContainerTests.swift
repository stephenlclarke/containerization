//===----------------------------------------------------------------------===//
// Copyright © 2025-2026 Apple Inc. and the Containerization project authors.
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

import ContainerizationArchive
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import ContainerizationOS
import Foundation
import Synchronization
import Testing

import struct ContainerizationOCI.ImageConfig
import struct ContainerizationOCI.LinuxDevice
import struct ContainerizationOCI.LinuxDeviceCgroup
import enum ContainerizationOCI.LinuxNamespaceType
import struct ContainerizationOCI.Mount
import struct ContainerizationOCI.Spec

@testable import Containerization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct LinuxContainerTests {

    @Test func defaultOCIMountsKeepsTheDevicePathAndUsesTmpfs() throws {
        let mounts = LinuxContainer.defaultOCIMounts()
        let device = try #require(mounts.first { $0.destination == "/dev" })
        #expect(device.type == "tmpfs")
        #expect(device.options.contains("size=65536k"))
        #expect(mounts.filter { $0.destination == "/dev" }.count == 1)
    }

    @Test func copiesFileBytesAcrossChunksAndReportsDescriptorErrors() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appending(path: "input")
        let output = directory.appending(path: "output")
        let bytes = Data((0..<71).map(UInt8.init))
        try bytes.write(to: input)
        try Data().write(to: output)
        let source = try FileHandle(forReadingFrom: input)
        let destination = try FileHandle(forWritingTo: output)
        defer {
            try? source.close()
            try? destination.close()
        }

        try LinuxContainer.transferFileBytes(from: source.fileDescriptor, to: destination.fileDescriptor, chunkSize: 7, operation: "copyIn", writingToVsock: true)
        #expect(try Data(contentsOf: output) == bytes)
        #expect(throws: ContainerizationError.self) {
            try LinuxContainer.transferFileBytes(from: -1, to: destination.fileDescriptor, chunkSize: 7, operation: "copyOut", writingToVsock: false)
        }
        try source.seek(toOffset: 0)
        #expect(throws: ContainerizationError.self) {
            try LinuxContainer.transferFileBytes(from: source.fileDescriptor, to: -1, chunkSize: 7, operation: "copyIn", writingToVsock: true)
        }
    }

    @Test func archiveCopyRejectsNonPositiveChunkSizeBeforeContainerState() async throws {
        let container = try LinuxContainer(
            "copy-chunk-size-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init()
        )

        await #expect(throws: ContainerizationError.self) {
            try await container.copyIn(
                archive: .nullDevice,
                to: URL(filePath: "/tmp"),
                chunkSize: 0
            )
        }
        await #expect(throws: ContainerizationError.self) {
            try await container.copyOut(
                from: URL(filePath: "/tmp"),
                to: .nullDevice,
                chunkSize: -1
            )
        }
    }

    @Test func copyOutPreservesSourceModesWithoutPreservingOwnership() throws {
        let container = try LinuxContainer(
            "copy-out-mode-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: RecordingVirtualMachineManager(),
            configuration: .init()
        )
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("copy-out-mode-\(UUID().uuidString)")
        try Data("copy mode fixture".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let fd = open(file.path, O_RDWR | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(fchmod(fd, 0o600) == 0)

        let originalAttributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let originalOwner = originalAttributes[.ownerAccountID]
        let originalGroup = originalAttributes[.groupOwnerAccountID]

        for mode: UInt32 in [0o000, 0o640, 0o664, 0o755] {
            let sourceMode = UInt32(S_IFREG) | mode
            let metadata = Vminitd.CopyMetadata(isArchive: false, totalSize: 0, mode: sourceMode, uid: 0, gid: 0)
            container.applyCopyOutAttributes(metadata, to: fd, preserveOwnership: false)

            let copiedAttributes = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect((copiedAttributes[.posixPermissions] as? NSNumber)?.uint32Value == mode)
            #expect(copiedAttributes[.ownerAccountID] as? NSNumber == originalOwner as? NSNumber)
            #expect(copiedAttributes[.groupOwnerAccountID] as? NSNumber == originalGroup as? NSNumber)
        }
    }

    @Test(arguments: ["relative-target", "missing-target", "/absolute-target"])
    func materializeCopyOutSymlinkPreservesTargetWithoutFollowing(target: String) throws {
        let container = try LinuxContainer(
            "copy-out-symlink-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init()
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copy-out-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archiveURL = directory.appendingPathComponent("source.tar.gz")
        try writeCopyOutSymlinkArchive(at: archiveURL, target: target)
        let archive = try FileHandle(forReadingFrom: archiveURL)
        defer { try? archive.close() }
        let destination = directory.appendingPathComponent("copied-link")

        try container.materializeCopyOutSymlink(
            archive: archive,
            destination: destination,
            expectedName: "link"
        )

        var status = stat()
        #expect(lstat(destination.path, &status) == 0)
        #expect(status.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: destination.path) == target)
        #expect(
            try Set(FileManager.default.contentsOfDirectory(atPath: directory.path))
                == ["copied-link", "source.tar.gz"]
        )
    }

    @Test func materializeCopyOutSymlinkAtomicallyReplacesFileAndCleansStagingOnFailure() throws {
        let container = try LinuxContainer(
            "copy-out-symlink-replacement-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init()
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copy-out-symlink-replacement-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archiveURL = directory.appendingPathComponent("source.tar.gz")
        try writeCopyOutSymlinkArchive(at: archiveURL, target: "replacement-target")
        let destination = directory.appendingPathComponent("output")
        try Data("old destination".utf8).write(to: destination)
        let archive = try FileHandle(forReadingFrom: archiveURL)
        defer { try? archive.close() }

        #expect(throws: ContainerizationError.self) {
            try container.materializeCopyOutSymlink(
                archive: archive,
                destination: destination,
                expectedName: "../output"
            )
        }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "old destination")

        try container.materializeCopyOutSymlink(
            archive: archive,
            destination: destination,
            expectedName: "link"
        )
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: destination.path) == "replacement-target")

        let protectedTarget = directory.appendingPathComponent("protected-target")
        try Data("do not truncate through symlink".utf8).write(to: protectedTarget)
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: protectedTarget)
        let replacementArchive = try FileHandle(forReadingFrom: archiveURL)
        defer { try? replacementArchive.close() }
        try container.materializeCopyOutSymlink(
            archive: replacementArchive,
            destination: destination,
            expectedName: "link"
        )
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: destination.path) == "replacement-target")
        #expect(try String(contentsOf: protectedTarget, encoding: .utf8) == "do not truncate through symlink")

        try FileManager.default.removeItem(at: destination)
        try Data("preserve me".utf8).write(to: destination)
        let nestedArchiveURL = directory.appendingPathComponent("nested-member.tar.gz")
        try writeCopyOutSymlinkArchive(at: nestedArchiveURL, target: "unused", memberPath: "nested/link")
        let nestedArchive = try FileHandle(forReadingFrom: nestedArchiveURL)
        defer { try? nestedArchive.close() }
        #expect(throws: ContainerizationError.self) {
            try container.materializeCopyOutSymlink(
                archive: nestedArchive,
                destination: destination,
                expectedName: "link"
            )
        }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "preserve me")

        let regularArchiveURL = directory.appendingPathComponent("regular-member.tar.gz")
        try writeCopyOutRegularArchive(at: regularArchiveURL, memberPath: "link")
        let regularArchive = try FileHandle(forReadingFrom: regularArchiveURL)
        defer { try? regularArchive.close() }
        #expect(throws: ContainerizationError.self) {
            try container.materializeCopyOutSymlink(
                archive: regularArchive,
                destination: destination,
                expectedName: "link"
            )
        }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "preserve me")

        let multiMemberArchiveURL = directory.appendingPathComponent("multi-member.tar.gz")
        try writeCopyOutSymlinkArchive(
            at: multiMemberArchiveURL,
            target: "unused",
            additionalMemberPath: "extra"
        )
        let multiMemberArchive = try FileHandle(forReadingFrom: multiMemberArchiveURL)
        defer { try? multiMemberArchive.close() }
        #expect(throws: ContainerizationError.self) {
            try container.materializeCopyOutSymlink(
                archive: multiMemberArchive,
                destination: destination,
                expectedName: "link"
            )
        }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "preserve me")

        let rejectedArchiveURL = directory.appendingPathComponent("rejected-member.tar.gz")
        try writeCopyOutSymlinkArchive(at: rejectedArchiveURL, target: "unused", memberPath: "../rejected")
        let rejectedArchive = try FileHandle(forReadingFrom: rejectedArchiveURL)
        defer { try? rejectedArchive.close() }
        #expect(throws: ContainerizationError.self) {
            try container.materializeCopyOutSymlink(
                archive: rejectedArchive,
                destination: destination,
                expectedName: "link"
            )
        }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "preserve me")

        let destinationDirectory = directory.appendingPathComponent("destination-directory", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: false)
        let directoryCollisionArchive = try FileHandle(forReadingFrom: archiveURL)
        defer { try? directoryCollisionArchive.close() }
        #expect(throws: ContainerizationError.self) {
            try container.materializeCopyOutSymlink(
                archive: directoryCollisionArchive,
                destination: destinationDirectory,
                expectedName: "link"
            )
        }
        #expect(
            try Set(FileManager.default.contentsOfDirectory(atPath: directory.path))
                == [
                    "source.tar.gz", "protected-target", "output", "nested-member.tar.gz", "rejected-member.tar.gz",
                    "multi-member.tar.gz", "regular-member.tar.gz", "destination-directory",
                ]
        )
    }

    @Test func materializeCopyOutSymlinkPreservesOwnershipWhenRequested() throws {
        let container = try LinuxContainer(
            "copy-out-symlink-ownership-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init()
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copy-out-symlink-ownership-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archiveURL = directory.appendingPathComponent("source.tar.gz")
        try writeCopyOutSymlinkArchive(at: archiveURL, target: "ownership-target")
        let archive = try FileHandle(forReadingFrom: archiveURL)
        defer { try? archive.close() }
        let destination = directory.appendingPathComponent("copied-link")
        let expectedUID = getuid()
        let expectedGID = getgid()

        try container.materializeCopyOutSymlink(
            archive: archive,
            destination: destination,
            expectedName: "link",
            preserveOwnership: true,
            uid: expectedUID,
            gid: expectedGID
        )

        var status = stat()
        #expect(lstat(destination.path, &status) == 0)
        #expect(status.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK))
        #expect(status.st_uid == expectedUID)
        #expect(status.st_gid == expectedGID)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: destination.path) == "ownership-target")
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["copied-link", "source.tar.gz"])
    }

    private func writeCopyOutSymlinkArchive(
        at url: URL,
        target: String,
        memberPath: String = "link",
        additionalMemberPath: String? = nil
    ) throws {
        let writer = try ArchiveWriter(format: .pax, filter: .gzip, file: url)
        let link = WriteEntry()
        link.path = memberPath
        link.fileType = .symbolicLink
        link.symlinkTarget = target
        link.size = 0
        try writer.writeEntry(entry: link, data: nil)
        if let additionalMemberPath {
            let extra = WriteEntry()
            extra.path = additionalMemberPath
            extra.fileType = .regular
            extra.permissions = 0o644
            extra.size = 1
            try writer.writeEntry(entry: extra, data: Data([0x41]))
        }
        try writer.finishEncoding()
    }

    private func writeCopyOutRegularArchive(at url: URL, memberPath: String) throws {
        let writer = try ArchiveWriter(format: .pax, filter: .gzip, file: url)
        let file = WriteEntry()
        file.path = memberPath
        file.fileType = .regular
        file.permissions = 0o644
        file.size = 1
        try writer.writeEntry(entry: file, data: Data([0x41]))
        try writer.finishEncoding()
    }

    @Test func copyInEncodesExplicitZeroModeWithoutChangingOtherModes() {
        #expect(LinuxContainer.encodeCopyInMode(0) == UInt32(S_IFREG))
        #expect(LinuxContainer.encodeCopyInMode(0o640) == 0o640)
        #expect(LinuxContainer.encodeCopyInMode(0o755) == 0o755)
    }

    @Test func copyOverloadsAreAvailableAfterCreateWithoutStartingWorkload() async throws {
        let manager = RecordingVirtualMachineManager()
        let container = try LinuxContainer(
            "copy-created-state-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init()
        )
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("copy-created-state-\(UUID().uuidString)")
        try Data("copy fixture".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        try await container.create()
        let vm = try #require(manager.vm)
        #expect(vm.agent.createdProcessSpec == nil)

        try await assertCopyOverloadsReachVM(container, source: source)

        #expect(vm.startCalls == 1)
        #expect(vm.agent.createdProcessSpec == nil)
    }

    @Test func copyOverloadsRemainAvailableAfterWorkloadStarts() async throws {
        let manager = RecordingVirtualMachineManager()
        let container = try LinuxContainer(
            "copy-started-state-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init()
        )
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("copy-started-state-\(UUID().uuidString)")
        try Data("copy fixture".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        try await container.create()
        try await container.start()
        let vm = try #require(manager.vm)
        #expect(vm.agent.createdProcessSpec != nil)

        try await assertCopyOverloadsReachVM(container, source: source)

        #expect(vm.agent.createdProcessSpec != nil)
    }

    @Test func copyOverloadsStillRejectInitializedStoppedAndPausedStates() async throws {
        let initialized = try LinuxContainer(
            "copy-initialized-state-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: RecordingVirtualMachineManager(),
            configuration: .init()
        )
        try await assertCopyOverloadsRejectState(initialized)

        let stopped = try LinuxContainer(
            "copy-stopped-state-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: RecordingVirtualMachineManager(),
            configuration: .init()
        )
        try await stopped.create()
        try await stopped.stop()
        try await assertCopyOverloadsRejectState(stopped)

        let paused = try LinuxContainer(
            "copy-paused-state-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: RecordingVirtualMachineManager(),
            configuration: .init()
        )
        try await paused.create()
        try await paused.start()
        try await paused.pause()
        try await assertCopyOverloadsRejectState(paused)
        try await paused.resume()
        try await paused.stop()
    }

    @Test func copyOverloadsRethrowTheOriginalContainerError() async throws {
        let startError = ContainerizationError(.internalError, message: "VM startup failed")
        let container = try LinuxContainer(
            "copy-errored-state-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: RecordingVirtualMachineManager(startError: startError),
            configuration: .init()
        )
        await #expect(throws: ContainerizationError.self) {
            try await container.create()
        }

        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("copy-errored-state-\(UUID().uuidString)")
        try Data("copy fixture".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        for error in await copyErrors(container, source: source) {
            #expect(error.code == .internalError)
            #expect(error.message == "VM startup failed")
        }
    }

    private func assertCopyOverloadsReachVM(_ container: LinuxContainer, source: URL) async throws {
        let archiveInput = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/null"))
        defer { try? archiveInput.close() }
        let archiveOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: "/dev/null"))
        defer { try? archiveOutput.close() }

        let fileIn = await #expect(throws: ContainerizationError.self) {
            try await container.copyIn(from: source, to: URL(filePath: "/copy-target"))
        }
        #expect(fileIn?.code == .unsupported)

        let archiveIn = await #expect(throws: ContainerizationError.self) {
            try await container.copyIn(archive: archiveInput, to: URL(filePath: "/copy-target"))
        }
        #expect(archiveIn?.code == .internalError)
        #expect(archiveIn?.message == "listen should not be called by LinuxContainerTests")

        let fileOut = await #expect(throws: ContainerizationError.self) {
            try await container.copyOut(
                from: URL(filePath: "/copy-source"),
                to: URL(filePath: "/tmp/copy-created-state-output"),
                createParents: false
            )
        }
        #expect(fileOut?.code == .internalError)
        #expect(fileOut?.message == "listen should not be called by LinuxContainerTests")

        let archiveOut = await #expect(throws: ContainerizationError.self) {
            try await container.copyOut(from: URL(filePath: "/copy-source"), to: archiveOutput)
        }
        #expect(archiveOut?.code == .internalError)
        #expect(archiveOut?.message == "listen should not be called by LinuxContainerTests")
    }

    private func assertCopyOverloadsRejectState(_ container: LinuxContainer) async throws {
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("copy-invalid-state-\(UUID().uuidString)")
        try Data("copy fixture".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let errors = await copyErrors(container, source: source)
        for error in errors {
            #expect(error.code == .invalidState)
        }
        #expect(
            errors.map(\.message) == [
                "failed to copyIn: container filesystem must be prepared or running",
                "failed to copyIn: container filesystem must be prepared or running",
                "failed to copyOut: container filesystem must be prepared or running",
                "failed to copyOut: container filesystem must be prepared or running",
            ]
        )
    }

    private func copyErrors(_ container: LinuxContainer, source: URL) async -> [ContainerizationError] {
        var errors = [ContainerizationError]()
        do {
            try await container.copyIn(from: source, to: URL(filePath: "/copy-target"))
            Issue.record("expected copyIn to reject the container state")
        } catch let error as ContainerizationError {
            errors.append(error)
        } catch {
            Issue.record("expected ContainerizationError, got \(error)")
        }
        let archiveInput: FileHandle
        do {
            archiveInput = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/null"))
        } catch {
            Issue.record("failed to open archive fixture: \(error)")
            return errors
        }
        defer { try? archiveInput.close() }
        do {
            try await container.copyIn(archive: archiveInput, to: URL(filePath: "/copy-target"))
            Issue.record("expected archive copyIn to reject the container state")
        } catch let error as ContainerizationError {
            errors.append(error)
        } catch {
            Issue.record("expected ContainerizationError, got \(error)")
        }
        do {
            try await container.copyOut(
                from: URL(filePath: "/copy-source"),
                to: URL(filePath: "/tmp/copy-invalid-state-output"),
                createParents: false
            )
            Issue.record("expected copyOut to reject the container state")
        } catch let error as ContainerizationError {
            errors.append(error)
        } catch {
            Issue.record("expected ContainerizationError, got \(error)")
        }
        let archiveOutput: FileHandle
        do {
            archiveOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: "/dev/null"))
        } catch {
            Issue.record("failed to open archive output fixture: \(error)")
            return errors
        }
        defer { try? archiveOutput.close() }
        do {
            try await container.copyOut(from: URL(filePath: "/copy-source"), to: archiveOutput)
            Issue.record("expected archive copyOut to reject the container state")
        } catch let error as ContainerizationError {
            errors.append(error)
        } catch {
            Issue.record("expected ContainerizationError, got \(error)")
        }
        return errors
    }

    @Test func ipv6OnlyInterfaceOmitsIPv4GuestConfiguration() async throws {
        let agent = RecordingVirtualMachineAgent()
        let ipv6Address = try CIDRv6("fd00:2026:806::2/64")
        let ipv6Gateway = try IPv6Address("fd00:2026:806::1")
        let interface = NATInterface(
            ipv6Address: ipv6Address,
            ipv6Gateway: ipv6Gateway
        )

        try await agent.setupInterface(
            interface,
            name: "eth0",
            initialName: "eth0",
            setDefaultRoute: true,
            logger: nil
        )

        #expect(agent.addressRequests == [.init(ipv6Address: ipv6Address)])
        #expect(agent.linkRouteRequests.isEmpty)
        #expect(agent.defaultRouteRequests == [.init(ipv6Gateway: ipv6Gateway)])
        #expect(agent.upRequests == ["eth0"])
    }

    @Test func processInitFromImageConfigWithAllFields() {
        let imageConfig = ImageConfig(
            user: "appuser",
            env: ["NODE_ENV=production", "PORT=3000"],
            entrypoint: ["/usr/bin/node"],
            cmd: ["app.js", "--verbose"],
            workingDir: "/app"
        )

        let process = LinuxProcessConfiguration(from: imageConfig)

        #expect(process.workingDirectory == "/app")
        #expect(process.environmentVariables == ["NODE_ENV=production", "PORT=3000"])
        #expect(process.arguments == ["/usr/bin/node", "app.js", "--verbose"])
        #expect(process.user.username == "appuser")
    }

    @Test func processInitFromImageConfigWithNilValues() {
        let imageConfig = ImageConfig(
            user: nil,
            env: nil,
            entrypoint: nil,
            cmd: nil,
            workingDir: nil
        )

        let process = LinuxProcessConfiguration(from: imageConfig)

        #expect(process.workingDirectory == "/")
        #expect(process.environmentVariables == [])
        #expect(process.arguments == [])
        #expect(process.user.username == "")  // Default User() has empty string username
    }

    @Test func processInitFromImageConfigEntrypointAndCmdConcatenation() {
        let imageConfig = ImageConfig(
            entrypoint: ["/bin/sh", "-c"],
            cmd: ["echo 'hello'", "&&", "sleep 10"]
        )

        let process = LinuxProcessConfiguration(from: imageConfig)

        #expect(process.arguments == ["/bin/sh", "-c", "echo 'hello'", "&&", "sleep 10"])
    }

    @Test func runtimeSpecIncludesConfiguredOOMScoreAdjustment() throws {
        let container = try LinuxContainer(
            "oom-score-adj-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(arguments: ["/bin/sh"], oomScoreAdj: -250))
        )

        let process = try #require(container.generateRuntimeSpec(for: .containerInit).process)
        #expect(process.oomScoreAdj == -250)
    }

    @Test func runtimeSpecIncludesConfiguredAnnotations() throws {
        let annotations = [
            "com.example.owner": "platform",
            "com.example.purpose": "local-development",
        ]
        let container = try LinuxContainer(
            "annotations-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), annotations: annotations)
        )

        #expect(try container.generateRuntimeSpec(for: .containerInit).annotations == annotations)
    }

    @Test func defaultCapabilitiesAreRestrictedOCISet() {
        // Regression guard against shipping `.allCapabilities` as the default.
        // A default container must not receive CAP_SYS_ADMIN, which would let it
        // write /proc/sys/kernel/core_pattern and escape to guest-root. Cover both
        // construction paths: the no-argument init and the memberwise init.
        let viaProperty = LinuxProcessConfiguration()
        let viaInit = LinuxProcessConfiguration(arguments: ["/bin/sh"])

        for caps in [viaProperty.capabilities, viaInit.capabilities] {
            for set in [caps.bounding, caps.effective, caps.permitted, caps.inheritable, caps.ambient] {
                #expect(!set.contains(.sysAdmin), "default capabilities must not include CAP_SYS_ADMIN")
            }
        }

        let expected = LinuxCapabilities.defaultOCICapabilities
        #expect(viaProperty.capabilities.bounding == expected.bounding)
        #expect(viaProperty.capabilities.effective == expected.effective)
        #expect(viaProperty.capabilities.permitted == expected.permitted)
        #expect(viaProperty.capabilities.inheritable == expected.inheritable)
        #expect(viaProperty.capabilities.ambient == expected.ambient)
        #expect(viaInit.capabilities.bounding == expected.bounding)
    }

    @Test func defaultMaskedAndReadonlyPathsAreOCISet() {
        // Regression guard: masked/readonly paths must default to the OCI
        // standard set now that capabilities default to the restricted baseline.
        // Without CAP_SYS_ADMIN a workload can't unmount these, so the defaults
        // are meaningful defense-in-depth — shipping empty defaults would leave
        // /proc/kcore and friends exposed. Cover both construction paths and
        // both configuration types.
        let expectedMasked = LinuxContainer.defaultMaskedPaths()
        let expectedReadonly = LinuxContainer.defaultReadonlyPaths()

        // Sensitive kernel paths must actually be in the defaults.
        #expect(expectedMasked.contains("/proc/kcore"))
        #expect(expectedMasked.contains("/sys/firmware"))
        #expect(expectedReadonly.contains("/proc/sys"))

        let containerViaProperty = LinuxContainer.Configuration()
        let containerViaInit = LinuxContainer.Configuration(process: LinuxProcessConfiguration(arguments: ["/bin/sh"]))
        let pod = LinuxPod.ContainerConfiguration()

        for config in [containerViaProperty, containerViaInit] {
            #expect(config.maskedPaths == expectedMasked)
            #expect(config.readonlyPaths == expectedReadonly)
        }
        #expect(pod.maskedPaths == expectedMasked)
        #expect(pod.readonlyPaths == expectedReadonly)
    }

    @Test func runtimeSpecIncludesConfiguredBlockIO() throws {
        let blockIO = LinuxBlockIO(
            weight: 500,
            leafWeight: 300,
            weightDevice: [
                Containerization.LinuxWeightDevice(major: 8, minor: 0, weight: 700, leafWeight: 400)
            ],
            throttleReadBpsDevice: [
                Containerization.LinuxThrottleDevice(major: 8, minor: 16, rate: 1_048_576)
            ],
            throttleWriteBpsDevice: [
                Containerization.LinuxThrottleDevice(major: 8, minor: 32, rate: 2_097_152)
            ],
            throttleReadIOPSDevice: [
                Containerization.LinuxThrottleDevice(major: 8, minor: 48, rate: 1_000)
            ],
            throttleWriteIOPSDevice: [
                Containerization.LinuxThrottleDevice(major: 8, minor: 64, rate: 2_000)
            ]
        )

        let container = try LinuxContainer(
            "blkio-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), blockIO: blockIO)
        )

        let resources = try #require(container.generateRuntimeSpec(for: .containerInit).linux?.resources)
        let specBlockIO = try #require(resources.blockIO)

        #expect(specBlockIO.weight == 500)
        #expect(specBlockIO.leafWeight == 300)
        #expect(specBlockIO.weightDevice.first?.major == 8)
        #expect(specBlockIO.weightDevice.first?.minor == 0)
        #expect(specBlockIO.weightDevice.first?.weight == 700)
        #expect(specBlockIO.weightDevice.first?.leafWeight == 400)
        #expect(specBlockIO.throttleReadBpsDevice.first?.rate == 1_048_576)
        #expect(specBlockIO.throttleWriteBpsDevice.first?.rate == 2_097_152)
        #expect(specBlockIO.throttleReadIOPSDevice.first?.rate == 1_000)
        #expect(specBlockIO.throttleWriteIOPSDevice.first?.rate == 2_000)
    }

    @Test func runtimeSpecIncludesConfiguredMemoryReservation() throws {
        let container = try LinuxContainer(
            "memory-reservation-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), memoryReservationInBytes: Int64(512.mib()))
        )

        let memory = try #require(container.generateRuntimeSpec(for: .containerInit).linux?.resources?.memory)
        let limit = try #require(memory.limit)
        let reservation = try #require(memory.reservation)

        #expect(limit == Int64(1024.mib()))
        #expect(reservation == Int64(512.mib()))
    }

    @Test func runtimeSpecPreservesLargestMemoryReservation() throws {
        let container = try LinuxContainer(
            "maximum-memory-reservation-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), memoryReservationInBytes: .max)
        )

        let reservation = try #require(container.generateRuntimeSpec(for: .containerInit).linux?.resources?.memory?.reservation)

        #expect(reservation == .max)
    }

    @Test func runtimeSpecIncludesConfiguredMemorySwapLimit() throws {
        let container = try LinuxContainer(
            "memory-swap-limit-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(
                process: .init(),
                memorySwapLimitInBytes: Int64(1536.mib())
            )
        )

        let memory = try #require(container.generateRuntimeSpec(for: .containerInit).linux?.resources?.memory)
        let limit = try #require(memory.limit)
        let swap = try #require(memory.swap)

        #expect(limit == Int64(1024.mib()))
        #expect(swap == Int64(1536.mib()))
    }

    @Test func runtimeSpecPreservesUnlimitedMemorySwapLimit() throws {
        let container = try LinuxContainer(
            "unlimited-memory-swap-limit-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), memorySwapLimitInBytes: -1)
        )

        let swap = try #require(container.generateRuntimeSpec(for: .containerInit).linux?.resources?.memory?.swap)

        #expect(swap == -1)
    }

    @Test func runtimeSpecIncludesConfiguredPidsLimit() throws {
        let container = try LinuxContainer(
            "pids-limit-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), pidsLimit: 128)
        )

        let resources = try #require(container.generateRuntimeSpec(for: .containerInit).linux?.resources)

        #expect(resources.pids?.limit == 128)
    }

    @Test func runtimeSpecIncludesConfiguredCPUShares() throws {
        let container = try LinuxContainer(
            "cpu-shares-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), cpuShares: 512)
        )

        let resources = try #require(container.generateRuntimeSpec(for: .containerInit).linux?.resources)

        #expect(resources.cpu?.shares == 512)
    }

    @Test func runtimeSpecIncludesConfiguredCPUSet() throws {
        let container = try LinuxContainer(
            "cpu-set-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), cpuSet: "0-1")
        )

        let resources = try #require(container.generateRuntimeSpec(for: .containerInit).linux?.resources)

        #expect(resources.cpu?.cpus == "0-1")
    }

    @Test func runtimeSpecIncludesConfiguredFractionalCPUQuota() throws {
        let container = try LinuxContainer(
            "fractional-cpu-quota-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), cpus: 1, cpuQuotaInMicroseconds: 25_000)
        )

        let cpu = try #require(container.generateRuntimeSpec(for: .containerInit).linux?.resources?.cpu)

        #expect(cpu.quota == 25_000)
        #expect(cpu.period == 100_000)
    }

    @Test func runtimeSpecIncludesConfiguredCPUQuotaAndPeriod() throws {
        let container = try LinuxContainer(
            "cpu-quota-period-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(
                process: .init(),
                cpus: 1,
                cpuQuotaInMicroseconds: 50_000,
                cpuPeriodInMicroseconds: 200_000
            )
        )

        let cpu = try #require(container.generateRuntimeSpec(for: .containerInit).linux?.resources?.cpu)

        #expect(cpu.quota == 50_000)
        #expect(cpu.period == 200_000)
    }

    @Test func runtimeSpecRetainsUnlimitedQuotaForConfiguredCPUPeriod() throws {
        let container = try LinuxContainer(
            "cpu-period-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), cpus: 1, cpuPeriodInMicroseconds: 200_000)
        )

        let cpu = try #require(container.generateRuntimeSpec(for: .containerInit).linux?.resources?.cpu)

        #expect(cpu.quota == nil)
        #expect(cpu.period == 200_000)
    }

    @Test func runtimeSpecIncludesConfiguredDeviceCgroupRules() throws {
        let deviceRules = [
            LinuxDeviceCgroup(allow: true, type: "c", major: 1, minor: 3, access: "mr"),
            LinuxDeviceCgroup(allow: true, type: "a", major: nil, minor: nil, access: "rwm"),
        ]

        let container = try LinuxContainer(
            "device-cgroup-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), deviceCgroupRules: deviceRules)
        )

        let resources = try #require(container.generateRuntimeSpec(for: .containerInit).linux?.resources)

        #expect(resources.devices.count == 2)
        #expect(resources.devices[0].allow)
        #expect(resources.devices[0].type == "c")
        #expect(resources.devices[0].major == 1)
        #expect(resources.devices[0].minor == 3)
        #expect(resources.devices[0].access == "mr")
        #expect(resources.devices[1].allow)
        #expect(resources.devices[1].type == "a")
        #expect(resources.devices[1].major == nil)
        #expect(resources.devices[1].minor == nil)
        #expect(resources.devices[1].access == "rwm")
    }

    @Test func runtimeSpecIncludesConfiguredDeviceNodes() throws {
        let devices = [
            LinuxDevice(
                path: "/dev/xnull",
                type: "c",
                major: 1,
                minor: 3,
                fileMode: 0o666,
                uid: 0,
                gid: 0
            )
        ]

        let container = try LinuxContainer(
            "device-node-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), devices: devices)
        )

        let specDevices = try #require(container.generateRuntimeSpec(for: .containerInit).linux?.devices)

        #expect(specDevices.count == 1)
        #expect(specDevices[0].path == "/dev/xnull")
        #expect(specDevices[0].type == "c")
        #expect(specDevices[0].major == 1)
        #expect(specDevices[0].minor == 3)
        #expect(specDevices[0].fileMode == 0o666)
        #expect(specDevices[0].uid == 0)
        #expect(specDevices[0].gid == 0)
    }

    @Test func runtimeSpecCanUseHostPIDNamespace() throws {
        let isolatedContainer = try LinuxContainer(
            "pid-isolated-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init()
        )
        let hostPIDContainer = try LinuxContainer(
            "pid-host-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), hostPIDNamespace: true)
        )

        let isolatedNamespaces = try #require(isolatedContainer.generateRuntimeSpec(for: .containerInit).linux?.namespaces)
        let hostPIDNamespaces = try #require(hostPIDContainer.generateRuntimeSpec(for: .containerInit).linux?.namespaces)

        #expect(isolatedNamespaces.contains { $0.type == .pid })
        #expect(!hostPIDNamespaces.contains { $0.type == .pid })
        #expect(
            hostPIDNamespaces.map { $0.type } == [
                LinuxNamespaceType.cgroup,
                LinuxNamespaceType.ipc,
                LinuxNamespaceType.mount,
                LinuxNamespaceType.uts,
            ])
    }

    @Test func runtimeSpecCanUseHostCgroupNamespace() throws {
        let isolatedContainer = try LinuxContainer(
            "cgroup-isolated-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init()
        )
        let hostCgroupContainer = try LinuxContainer(
            "cgroup-host-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), hostCgroupNamespace: true)
        )

        let isolatedNamespaces = try #require(isolatedContainer.generateRuntimeSpec(for: .containerInit).linux?.namespaces)
        let hostCgroupNamespaces = try #require(hostCgroupContainer.generateRuntimeSpec(for: .containerInit).linux?.namespaces)

        #expect(isolatedNamespaces.contains { $0.type == .cgroup })
        #expect(!hostCgroupNamespaces.contains { $0.type == .cgroup })
        #expect(
            hostCgroupNamespaces.map { $0.type } == [
                LinuxNamespaceType.ipc,
                LinuxNamespaceType.mount,
                LinuxNamespaceType.pid,
                LinuxNamespaceType.uts,
            ])
    }

    @Test func runtimeSpecPlacesContainerUnderRelativeCgroupParent() throws {
        let container = try LinuxContainer(
            "cgroup-parent-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), cgroupParent: "build/interactive")
        )

        let linux = try #require(container.generateRuntimeSpec(for: .containerInit).linux)
        #expect(linux.cgroupsPath == "/container/build/interactive/cgroup-parent-test")
    }

    @Test func cgroupParentRejectsAbsoluteAndTraversalPaths() {
        for parent in ["", "/root", ".", "..", "build/../escape", "build//interactive", "build/"] {
            var configuration = LinuxContainer.Configuration()
            configuration.cgroupParent = parent

            #expect(throws: ContainerizationError.self) {
                try LinuxContainer(
                    "cgroup-parent-invalid",
                    rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
                    vmm: StubVirtualMachineManager(),
                    configuration: configuration
                )
            }
        }
    }

    @Test func runtimeSpecCanUseHostIPCAndUTSNamespaces() throws {
        let isolatedContainer = try LinuxContainer(
            "ipc-uts-isolated-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init()
        )
        let hostNamespaceContainer = try LinuxContainer(
            "ipc-uts-host-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), hostIPCNamespace: true, hostUTSNamespace: true)
        )

        let isolatedNamespaces = try #require(isolatedContainer.generateRuntimeSpec(for: .containerInit).linux?.namespaces)
        let hostNamespaces = try #require(hostNamespaceContainer.generateRuntimeSpec(for: .containerInit).linux?.namespaces)

        #expect(isolatedNamespaces.contains { $0.type == .ipc })
        #expect(isolatedNamespaces.contains { $0.type == .uts })
        #expect(!hostNamespaces.contains { $0.type == .ipc })
        #expect(!hostNamespaces.contains { $0.type == .uts })
        #expect(
            hostNamespaces.map { $0.type } == [
                LinuxNamespaceType.cgroup,
                LinuxNamespaceType.mount,
                LinuxNamespaceType.pid,
            ])
    }

    @Test func runtimeSpecCanUsePrivateGuestUserNamespace() throws {
        let container = try LinuxContainer(
            "private-user-namespace-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init(process: .init(), privateUserNamespace: true)
        )

        let linux = try #require(container.generateRuntimeSpec(for: .containerInit).linux)
        #expect(linux.namespaces.contains { $0.type == .user && $0.path.isEmpty })
        let uidMapping = try #require(linux.uidMappings.first)
        let gidMapping = try #require(linux.gidMappings.first)
        #expect(linux.uidMappings.count == 1)
        #expect(linux.gidMappings.count == 1)
        #expect(uidMapping.containerID == 0)
        #expect(uidMapping.hostID == 0)
        #expect(uidMapping.size == UInt32.max)
        #expect(gidMapping.containerID == 0)
        #expect(gidMapping.hostID == 0)
        #expect(gidMapping.size == UInt32.max)
    }

    @Test func pauseAndResumeTransitionRunningContainer() async throws {
        let manager = RecordingVirtualMachineManager()
        let container = try LinuxContainer(
            "pause-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init()
        )

        try await container.create()
        try await container.start()

        let vm = try #require(manager.vm)

        try await container.pause()
        #expect(vm.state == .running)
        #expect(vm.pauseCalls == 1)
        #expect(vm.resumeCalls == 0)

        try await container.resume()
        #expect(vm.state == .running)
        #expect(vm.pauseCalls == 1)
        #expect(vm.resumeCalls == 1)
    }

    @Test func liveMemoryTargetIncludesVirtualMachineOverhead() async throws {
        let manager = RecordingVirtualMachineManager()
        let container = try LinuxContainer(
            "memory-target-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init(
                process: .init(),
                memoryInBytes: 512.mib(),
                memoryOverhead: 64.mib()
            )
        )

        try await container.create()
        try await container.setMemoryTarget(256.mib())

        let vm = try #require(manager.vm)
        #expect(vm.memoryTargets == [320.mib()])
    }

    @Test func liveMemoryTargetRequiresCreatedContainer() async throws {
        let container = try LinuxContainer(
            "memory-target-state-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: RecordingVirtualMachineManager(),
            configuration: .init()
        )

        await #expect(throws: ContainerizationError.self) {
            try await container.setMemoryTarget(256.mib())
        }
    }

    @Test func virtualMachineMemoryTargetRejectsOverflow() throws {
        #expect(throws: ContainerizationError.self) {
            try LinuxContainer.virtualMachineMemoryTarget(
                workloadMemoryInBytes: UInt64.max,
                overheadInBytes: 1
            )
        }
    }

    @Test func createStopsVirtualMachineAfterStartFailure() async throws {
        let startError = ContainerizationError(.internalError, message: "start failed")
        let manager = RecordingVirtualMachineManager(startError: startError)
        let container = try LinuxContainer(
            "start-failure-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init()
        )

        do {
            try await container.create()
            Issue.record("expected create to fail")
        } catch let error as ContainerizationError {
            #expect(error.code == .internalError)
            #expect(error.description.contains("start failed"))
        }

        let vm = try #require(manager.vm)
        #expect(vm.startCalls == 1)
        #expect(vm.stopCalls == 1)
        #expect(vm.state == .stopped)

        do {
            try await container.create()
            Issue.record("expected the failed container state to remain terminal")
        } catch let error as ContainerizationError {
            #expect(error.code == .internalError)
            #expect(error.description.contains("start failed"))
        }
        #expect(vm.startCalls == 1)
    }

    @Test func podCreateStopsVirtualMachineAfterStartFailure() async throws {
        let startError = ContainerizationError(.internalError, message: "start failed")
        let manager = RecordingVirtualMachineManager(startError: startError)
        let pod = try LinuxPod("pod-start-failure-test", vmm: manager) { _ in }

        do {
            try await pod.create()
            Issue.record("expected create to fail")
        } catch let error as ContainerizationError {
            #expect(error.code == .internalError)
            #expect(error.description.contains("start failed"))
        }

        let vm = try #require(manager.vm)
        #expect(vm.startCalls == 1)
        #expect(vm.stopCalls == 1)
        #expect(vm.state == .stopped)
    }

    @Test func graphicsConfigurationIsForwardedToVM() async throws {
        let manager = RecordingVirtualMachineManager()
        let container = try LinuxContainer(
            "graphics-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init(
                process: .init(),
                graphics: .display()
            )
        )

        try await container.create()

        let configuration = try #require(manager.vm?.configuration)
        #expect(configuration.graphics == .display())
        #expect(configuration.graphics.isEnabled)
        #expect(configuration.graphics.hasDisplay)
    }

    @Test func graphicsConfigurationCanRetainTheMandatoryVZScanout() {
        var configuration = LinuxContainer.Configuration()

        configuration.graphics = .display()

        #expect(configuration.graphics == .display())
        #expect(configuration.graphics.isEnabled)
        #expect(configuration.graphics.hasDisplay)

        configuration.graphics = .virtioDevice

        #expect(configuration.graphics == .virtioDevice)
        #expect(configuration.graphics.isEnabled)
        #expect(!configuration.graphics.hasDisplay)
    }

    @Test func blockMountSubpathStagesASecureBindMount() async throws {
        let manager = RecordingVirtualMachineManager()
        let container = try LinuxContainer(
            "volume-subpath-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init(
                process: .init(arguments: ["/bin/sh"]),
                mounts: [
                    .block(
                        format: "ext4",
                        source: "/tmp/volume.img",
                        destination: "/data",
                        options: ["ro"],
                        subpath: "logs/app"
                    )
                ]
            )
        )

        try await container.create()
        let vm = try #require(manager.vm)
        let stageRequest = try #require(
            vm.agent.mountRequests.first { $0.destination == "/run/container/volume-subpath-test/subpaths/1" }
        )
        #expect(stageRequest.type == "none")
        #expect(stageRequest.source == "logs/app")
        #expect(stageRequest.options == ["bind", "ro"])
        #expect(stageRequest.sourceRoot == "/run/container/volume-subpath-test/volumes/1")

        try await container.start()
        let spec = try #require(vm.agent.createdProcessSpec)
        let mount = try #require(spec.mounts.first { $0.destination == "/data" })
        #expect(mount.type == "none")
        #expect(mount.source == "/run/container/volume-subpath-test/subpaths/1")
        #expect(mount.options == ["bind", "ro"])

        try await container.stop()
        #expect(
            vm.agent.umountRequests == [
                "/run/container/volume-subpath-test/rootfs",
                "/run/container/volume-subpath-test/subpaths/1",
                "/run/container/volume-subpath-test/volumes/1",
            ])
    }

    @Test func blockMountSubpathRejectsTraversal() async throws {
        let container = try LinuxContainer(
            "volume-subpath-traversal-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: RecordingVirtualMachineManager(),
            configuration: .init(
                process: .init(arguments: ["/bin/sh"]),
                mounts: [
                    .block(
                        format: "ext4",
                        source: "/tmp/volume.img",
                        destination: "/data",
                        subpath: "../../etc"
                    )
                ]
            )
        )

        do {
            try await container.create()
            Issue.record("Expected a mount subpath traversal error")
        } catch {
            #expect(String(describing: error).contains("escapes its volume root"))
        }
    }

    @available(*, deprecated)
    @Test func legacyGraphicsDeviceOnlyCaseRemainsUsable() {
        var configuration = LinuxContainer.Configuration()
        configuration.graphics = .deviceOnly

        #expect(configuration.graphics.isEnabled)
        #expect(!configuration.graphics.hasDisplay)
    }

    @Test func startDiscoversConfiguredGuestDeviceNodes() async throws {
        let manager = RecordingVirtualMachineManager()
        let container = try LinuxContainer(
            "guest-device-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init(
                process: .init(),
                guestDevices: [
                    LinuxGuestDeviceRequest(path: "/dev/dri/card0"),
                    LinuxGuestDeviceRequest(path: "/dev/dri/renderD128"),
                ]
            )
        )

        try await container.create()
        let vm = try #require(manager.vm)
        vm.agent.stats = [
            "/dev/dri/card0": characterDeviceStat(major: 226, minor: 0, uid: 0, gid: 44, mode: 0o660),
            "/dev/dri/renderD128": characterDeviceStat(major: 226, minor: 128, uid: 0, gid: 104, mode: 0o660),
        ]

        try await container.start()

        let spec = try #require(vm.agent.createdProcessSpec)
        let devices = try #require(spec.linux?.devices)
        let rules = try #require(spec.linux?.resources?.devices)
        #expect(devices.map(\.path) == ["/dev/dri/card0", "/dev/dri/renderD128"])
        #expect(devices.map(\.type) == ["c", "c"])
        #expect(devices.map(\.major) == [226, 226])
        #expect(devices.map(\.minor) == [0, 128])
        #expect(devices.map(\.fileMode) == [0o660, 0o660])
        #expect(devices.map(\.gid) == [44, 104])
        #expect(rules.map(\.major) == [226, 226])
        #expect(rules.map(\.minor) == [0, 128])
        #expect(rules.map(\.access) == ["rwm", "rwm"])
    }

    @Test func guestDeviceDiscoveryDeduplicatesNodesAndMapsTheirGroups() async throws {
        let manager = RecordingVirtualMachineManager()
        let container = try LinuxContainer(
            "guest-device-deduplication-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init(
                process: .init(
                    arguments: ["sleep", "infinity"],
                    user: .init(uid: 1000, gid: 1000, additionalGids: [2000])
                ),
                deviceCgroupRules: [
                    LinuxDeviceCgroup(allow: true, type: "c", major: 226, minor: 128, access: "r")
                ],
                devices: [
                    LinuxDevice(
                        path: "/dev/dri/renderD128",
                        type: "c",
                        major: 226,
                        minor: 128,
                        fileMode: 0o600,
                        uid: 0,
                        gid: 0
                    )
                ],
                guestDevices: [
                    LinuxGuestDeviceRequest(path: "/dev/dri/renderD128"),
                    LinuxGuestDeviceRequest(path: "/dev/dri/renderD128"),
                ]
            )
        )

        try await container.create()
        let vm = try #require(manager.vm)
        vm.agent.stats = [
            "/dev/dri/renderD128": characterDeviceStat(major: 226, minor: 128, uid: 0, gid: 104, mode: 0o660)
        ]

        try await container.start()

        let spec = try #require(vm.agent.createdProcessSpec)
        #expect(spec.linux?.devices.map(\.path) == ["/dev/dri/renderD128"])
        #expect(spec.linux?.devices.first?.gid == 104)
        #expect(spec.linux?.resources?.devices.count == 1)
        #expect(spec.linux?.resources?.devices.first?.access == "rwm")
        #expect(spec.process?.user.additionalGids == [2000, 104])
    }

    @Test func duplicateGuestDeviceRequestsKeepTheRequiredContract() async throws {
        let manager = RecordingVirtualMachineManager()
        let container = try LinuxContainer(
            "guest-device-required-deduplication-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init(
                process: .init(),
                guestDevices: [
                    LinuxGuestDeviceRequest(path: "/dev/dri/renderD128"),
                    LinuxGuestDeviceRequest(path: "/dev/dri/renderD128", required: false),
                ]
            )
        )

        try await container.create()

        do {
            try await container.start()
            Issue.record("expected missing required guest device error")
        } catch let error as ContainerizationError {
            #expect(error.code == .notFound)
            #expect(error.message.contains("required guest device not found: /dev/dri/renderD128"))
        }
    }

    @Test func optionalGuestDeviceNodeCanBeMissing() async throws {
        let manager = RecordingVirtualMachineManager()
        let container = try LinuxContainer(
            "guest-device-optional-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init(
                process: .init(),
                guestDevices: [
                    LinuxGuestDeviceRequest(path: "/dev/dri/card0"),
                    LinuxGuestDeviceRequest(path: "/dev/dri/renderD128", required: false),
                ]
            )
        )

        try await container.create()
        let vm = try #require(manager.vm)
        vm.agent.stats = [
            "/dev/dri/card0": characterDeviceStat(major: 226, minor: 0)
        ]

        try await container.start()

        let spec = try #require(vm.agent.createdProcessSpec)
        #expect(spec.linux?.devices.map(\.path) == ["/dev/dri/card0"])
        #expect(spec.linux?.resources?.devices.map(\.minor) == [0])
    }

    @Test func requiredGuestDeviceNodeMissingFailsStart() async throws {
        let manager = RecordingVirtualMachineManager()
        let container = try LinuxContainer(
            "guest-device-missing-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init(
                process: .init(),
                guestDevices: [LinuxGuestDeviceRequest(path: "/dev/dri/card0")]
            )
        )

        try await container.create()

        do {
            try await container.start()
            Issue.record("expected notFound error")
        } catch let error as ContainerizationError {
            #expect(error.code == .notFound)
            #expect(error.message.contains("required guest device not found: /dev/dri/card0"))
        }
    }

    @Test func pauseRequiresRunningContainer() async throws {
        let container = try LinuxContainer(
            "pause-invalid",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init()
        )

        await expectInvalidState {
            try await container.pause()
        }
    }

    @Test func resumeRequiresPausedContainer() async throws {
        let container = try LinuxContainer(
            "resume-invalid",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: StubVirtualMachineManager(),
            configuration: .init()
        )

        await expectInvalidState {
            try await container.resume()
        }
    }

    @Test func processIdentifiersAreReadFromTheAgent() async throws {
        let manager = RecordingVirtualMachineManager()
        let container = try LinuxContainer(
            "processes-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init()
        )

        try await container.create()
        try await container.start()

        let vm = try #require(manager.vm)
        vm.agent.processIdentifiers = [42, 7, 99]

        let identifiers = try await container.processIdentifiers()

        #expect(identifiers == [42, 7, 99])
        #expect(vm.agent.processContainerID == "processes-test")

        try await container.pause()
        vm.agent.processIdentifiers = [42, 99]

        let pausedIdentifiers = try await container.processIdentifiers()

        #expect(pausedIdentifiers == [42, 99])
    }

    @Test func processInfoRowsAreReadFromTheAgent() async throws {
        let manager = RecordingVirtualMachineManager()
        let container = try LinuxContainer(
            "process-info-test",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/"),
            vmm: manager,
            configuration: .init()
        )

        try await container.create()
        try await container.start()

        let vm = try #require(manager.vm)
        vm.agent.processInfo = [
            ContainerProcessInfo(
                uid: "root",
                pid: 42,
                ppid: 7,
                cpu: 0,
                startTime: "15:33",
                tty: "?",
                time: "00:00:00",
                command: "sleep 60"
            )
        ]

        let processes = try await container.processes()

        #expect(processes == vm.agent.processInfo)
        #expect(vm.agent.processInfoContainerID == "process-info-test")

        try await container.pause()
        vm.agent.processInfo = [
            ContainerProcessInfo(
                uid: "root",
                pid: 99,
                ppid: 42,
                cpu: 1,
                startTime: "15:34",
                tty: "?",
                time: "00:00:01",
                command: "sh"
            )
        ]

        let pausedProcesses = try await container.processes()

        #expect(pausedProcesses == vm.agent.processInfo)
    }

    @Test func ownedFileMountUsesGuestPrivateMaterialization() async throws {
        let directory = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("config.txt")
        let contents = Data("private configuration".utf8)
        try contents.write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o440], ofItemAtPath: source.path)

        var context = try FileMountContext.prepare(mounts: [
            .share(
                source: source.path,
                destination: "/etc/config.txt",
                options: ["ro"],
                fileOwnership: .init(uid: 1000, gid: 1001)
            )
        ])
        #expect(context.transformedMounts.isEmpty)

        let agent = RecordingVirtualMachineAgent()
        try await context.materializeOwnedFiles(containerID: "owned-file-test", agent: agent)

        #expect(
            agent.writeRequests == [
                .init(
                    path: "/run/container/owned-file-test/file-mounts/0",
                    data: contents,
                    mode: 0o440,
                    ownerUID: 1000,
                    ownerGID: 1001
                )
            ])
        let mounts = context.ociBindMounts()
        #expect(mounts.count == 1)
        let mount = try #require(mounts.first)
        #expect(mount.type == "none")
        #expect(mount.source == "/run/container/owned-file-test/file-mounts/0")
        #expect(mount.destination == "/etc/config.txt")
        #expect(mount.options == ["bind", "ro"])
    }

    @Test func emptyFileOwnershipKeepsTheUsualFileMountBehavior() throws {
        let directory = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("config.txt")
        try Data("configuration".utf8).write(to: source)

        let context = try FileMountContext.prepare(mounts: [
            .share(
                source: source.path,
                destination: "/etc/config.txt",
                fileOwnership: .init()
            )
        ])

        #expect(context.transformedMounts.count == 1)
        #expect(context.preparedMounts.count == 1)
        #expect(context.preparedMounts[0].ownership == nil)
    }

    @Test func fileMountUsesPreexposedGuestSource() async throws {
        let directory = FileManager.default.uniqueTemporaryDirectory(create: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("config.txt")
        try Data("configuration".utf8).write(to: source)

        var context = try FileMountContext.prepare(mounts: [
            .share(source: source.path, destination: "/etc/config.txt")
        ])
        let tag = try hashFilePath(path: directory.path)
        let guestSource = "/run/virtiofs/runtime-root/config"
        try await context.mountHoldingDirectories(
            vmMounts: [
                AttachedFilesystem(
                    type: "virtiofs",
                    source: tag,
                    destination: "/.file-mount-holding",
                    options: [],
                    guestSource: guestSource
                )
            ],
            agent: RecordingVirtualMachineAgent()
        )

        let mount = try #require(context.ociBindMounts().first)
        #expect(mount.source == "\(guestSource)/config.txt")
    }

}

struct LinuxPodGuestSetupTests {
    @Test func mountsWorkloadRootAndPodVolumeAndAppliesDNSOverrides() async throws {
        let manager = RecordingVirtualMachineManager()
        let pod = try LinuxPod("pod-setup", vmm: manager) {
            $0.dns = DNS(nameservers: ["192.0.2.1"])
            $0.volumes = [.init(name: "data", source: .tmpfs(sizeBytes: 4096), format: "tmpfs")]
        }
        try await pod.addContainer(
            "worker",
            rootfs: .block(format: "ext4", source: "/tmp/rootfs.img", destination: "/", options: ["ro"])
        ) {
            $0.dns = DNS(nameservers: ["192.0.2.2"])
        }

        try await pod.create()

        let vm = try #require(manager.vm)
        #expect(vm.startCalls == 1)
        let root = try #require(vm.agent.mountRequests.first { $0.destination == "/run/container/worker/rootfs" })
        #expect(root.source == "/tmp/rootfs.img")
        #expect(!root.options.contains("ro"))
        #expect(vm.agent.mountRequests.contains { $0.type == "tmpfs" && $0.destination == "/run/volumes/data" })
        #expect(
            vm.agent.dnsRequests == [
                .init(location: "/run/container/worker/rootfs", nameservers: ["192.0.2.2"]),
                .init(location: "/run", nameservers: ["192.0.2.1"]),
            ])

        let snapshot = await pod.snapshot()
        #expect(snapshot.state == .running)
        #expect(snapshot.workloads.map(\.id) == ["worker"])
        try await pod.stop()
        #expect(vm.stopCalls == 1)
    }
}

private struct StubVirtualMachineManager: VirtualMachineManager {
    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        fatalError("StubVirtualMachineManager.create should not be called by LinuxContainerTests")
    }
}

private func expectInvalidState(operation: () async throws -> Void) async {
    do {
        try await operation()
        Issue.record("expected invalidState error")
    } catch let error as ContainerizationError {
        #expect(error.code == .invalidState)
    } catch {
        Issue.record("expected ContainerizationError, got \(error)")
    }
}

private func characterDeviceStat(
    major: UInt64,
    minor: UInt64,
    uid: UInt32 = 0,
    gid: UInt32 = 0,
    mode: UInt32 = 0o666
) -> Stat {
    Stat(
        dev: 0,
        ino: 1,
        mode: UInt32(S_IFCHR) | mode,
        nlink: 1,
        uid: uid,
        gid: gid,
        rdev: linuxDeviceID(major: major, minor: minor),
        size: 0,
        blksize: 4096,
        blocks: 0,
        atime: TimeSpec(seconds: 0, nanoseconds: 0),
        mtime: TimeSpec(seconds: 0, nanoseconds: 0),
        ctime: TimeSpec(seconds: 0, nanoseconds: 0)
    )
}

private func linuxDeviceID(major: UInt64, minor: UInt64) -> UInt64 {
    ((major & 0xfff) << 8)
        | (minor & 0xff)
        | ((minor & ~UInt64(0xff)) << 12)
        | ((major & ~UInt64(0xfff)) << 32)
}

private final class RecordingVirtualMachineManager: VirtualMachineManager, @unchecked Sendable {
    private let state = Mutex<RecordingVirtualMachineInstance?>(nil)
    private let startError: ContainerizationError?

    init(startError: ContainerizationError? = nil) {
        self.startError = startError
    }

    var vm: RecordingVirtualMachineInstance? {
        state.withLock { $0 }
    }

    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        let vm = RecordingVirtualMachineInstance(
            configuration: config.configuration,
            startError: startError
        )
        state.withLock { $0 = vm }
        return vm
    }
}

private final class RecordingVirtualMachineInstance: VirtualMachineInstance, @unchecked Sendable {
    typealias Agent = RecordingVirtualMachineAgent

    private struct State {
        var value: VirtualMachineInstanceState = .unknown
        var startCalls = 0
        var stopCalls = 0
        var pauseCalls = 0
        var resumeCalls = 0
        var memoryTargets: [UInt64] = []
    }

    private let storage = Mutex<State>(State())
    private let startError: ContainerizationError?
    let agent = RecordingVirtualMachineAgent()

    let configuration: VMConfiguration
    let mounts: [String: [AttachedFilesystem]]

    var state: VirtualMachineInstanceState {
        storage.withLock { $0.value }
    }

    var pauseCalls: Int {
        storage.withLock { $0.pauseCalls }
    }

    var startCalls: Int {
        storage.withLock { $0.startCalls }
    }

    var stopCalls: Int {
        storage.withLock { $0.stopCalls }
    }

    var resumeCalls: Int {
        storage.withLock { $0.resumeCalls }
    }

    var memoryTargets: [UInt64] {
        storage.withLock { $0.memoryTargets }
    }

    init(
        configuration: VMConfiguration,
        startError: ContainerizationError? = nil
    ) {
        self.configuration = configuration
        self.startError = startError
        self.mounts = configuration.mountsByID.mapValues { mounts in
            mounts.map {
                AttachedFilesystem(
                    type: $0.type,
                    source: $0.source,
                    destination: $0.destination,
                    options: $0.options,
                    sourceSubpath: $0.sourceSubpath
                )
            }
        }
    }

    func dialAgent() async throws -> RecordingVirtualMachineAgent {
        agent
    }

    func dial(_ port: UInt32) async throws -> FileHandle {
        throw ContainerizationError(.internalError, message: "dial should not be called by LinuxContainerTests")
    }

    func listen(_ port: UInt32) throws -> VsockListener {
        throw ContainerizationError(.internalError, message: "listen should not be called by LinuxContainerTests")
    }

    func start() async throws {
        storage.withLock { $0.startCalls += 1 }
        if let startError {
            throw startError
        }
        storage.withLock { $0.value = .running }
    }

    func stop() async throws {
        storage.withLock {
            $0.stopCalls += 1
            $0.value = .stopped
        }
    }

    func pause() async throws {
        storage.withLock {
            $0.pauseCalls += 1
            $0.value = .running
        }
    }

    func resume() async throws {
        storage.withLock {
            $0.resumeCalls += 1
            $0.value = .running
        }
    }

    func setMemoryTarget(_ memoryInBytes: UInt64) async throws {
        storage.withLock { $0.memoryTargets.append(memoryInBytes) }
    }
}

private final class RecordingVirtualMachineAgent: VirtualMachineAgent, @unchecked Sendable {
    struct MountRequest: Equatable {
        var type: String
        var source: String
        var destination: String
        var options: [String]
        var sourceRoot: String?
    }

    struct DNSRequest: Equatable {
        var location: String
        var nameservers: [String]
    }

    struct WriteRequest: Equatable {
        var path: String
        var data: Data
        var mode: UInt32
        var ownerUID: UInt32?
        var ownerGID: UInt32?
    }

    private struct State {
        var processIdentifiers: [Int32] = []
        var processContainerID: String?
        var processInfo: [ContainerProcessInfo] = []
        var processInfoContainerID: String?
        var stats: [String: Stat] = [:]
        var createdProcessSpec: Spec?
        var writeRequests: [WriteRequest] = []
        var mountRequests: [MountRequest] = []
        var dnsRequests: [DNSRequest] = []
        var umountRequests: [String] = []
        var upRequests: [String] = []
        var addressRequests: [InterfaceAddress] = []
        var linkRouteRequests: [LinkRoute] = []
        var defaultRouteRequests: [DefaultRoute] = []
    }

    private let storage = Mutex<State>(State())

    var processIdentifiers: [Int32] {
        get {
            storage.withLock { $0.processIdentifiers }
        }
        set {
            storage.withLock { $0.processIdentifiers = newValue }
        }
    }

    var processInfo: [ContainerProcessInfo] {
        get {
            storage.withLock { $0.processInfo }
        }
        set {
            storage.withLock { $0.processInfo = newValue }
        }
    }

    var processContainerID: String? {
        storage.withLock { $0.processContainerID }
    }

    var processInfoContainerID: String? {
        storage.withLock { $0.processInfoContainerID }
    }

    var stats: [String: Stat] {
        get {
            storage.withLock { $0.stats }
        }
        set {
            storage.withLock { $0.stats = newValue }
        }
    }

    var createdProcessSpec: Spec? {
        storage.withLock { $0.createdProcessSpec }
    }

    var writeRequests: [WriteRequest] {
        storage.withLock { $0.writeRequests }
    }

    var mountRequests: [MountRequest] {
        storage.withLock { $0.mountRequests }
    }

    var umountRequests: [String] {
        storage.withLock { $0.umountRequests }
    }

    var upRequests: [String] {
        storage.withLock { $0.upRequests }
    }

    var addressRequests: [InterfaceAddress] {
        storage.withLock { $0.addressRequests }
    }

    var linkRouteRequests: [LinkRoute] {
        storage.withLock { $0.linkRouteRequests }
    }

    var defaultRouteRequests: [DefaultRoute] {
        storage.withLock { $0.defaultRouteRequests }
    }

    func standardSetup() async throws {}

    func close() async throws {}

    func filesystemOperation(
        operation: FilesystemOperation,
        path: String,
        containerID: String?
    ) async throws {}

    func getenv(key: String) async throws -> String {
        ""
    }

    func setenv(key: String, value: String) async throws {}

    func mount(_ mount: ContainerizationOCI.Mount) async throws {
        try await self.mount(mount, sourceRoot: Optional<String>.none)
    }

    func mount(_ mount: ContainerizationOCI.Mount, sourceRoot: String?) async throws {
        storage.withLock {
            $0.mountRequests.append(
                .init(
                    type: mount.type,
                    source: mount.source,
                    destination: mount.destination,
                    options: mount.options,
                    sourceRoot: sourceRoot
                )
            )
        }
    }

    func umount(path: String, flags: Int32) async throws {
        storage.withLock { $0.umountRequests.append(path) }
    }

    func mkdir(path: String, all: Bool, perms: UInt32) async throws {}

    func kill(pid: Int32, signal: Int32) async throws -> Int32 {
        0
    }

    func sync() async throws {}

    func writeFile(
        path: String,
        data: Data,
        flags: WriteFileFlags,
        mode: UInt32,
        ownerUID: UInt32?,
        ownerGID: UInt32?
    ) async throws {
        storage.withLock {
            $0.writeRequests.append(
                .init(path: path, data: data, mode: mode, ownerUID: ownerUID, ownerGID: ownerGID)
            )
        }
    }

    func stat(path: URL) async throws -> Stat {
        guard let stat = storage.withLock({ $0.stats[path.path] }) else {
            throw ContainerizationError(.notFound, message: "stat: path not found '\(path.path)'")
        }
        return stat
    }

    func createProcess(
        id: String,
        containerID: String?,
        stdinPort: UInt32?,
        stdoutPort: UInt32?,
        stderrPort: UInt32?,
        ociRuntimePath: String?,
        configuration: ContainerizationOCI.Spec,
        options: Data?
    ) async throws {
        storage.withLock { $0.createdProcessSpec = configuration }
    }

    func startProcess(id: String, containerID: String?) async throws -> Int32 {
        1
    }

    func signalProcess(id: String, containerID: String?, signal: Int32) async throws {}

    func resizeProcess(id: String, containerID: String?, columns: UInt32, rows: UInt32) async throws {}

    func waitProcess(id: String, containerID: String?, timeoutInSeconds: Int64?) async throws -> Containerization.ExitStatus {
        Containerization.ExitStatus(exitCode: 0)
    }

    func deleteProcess(id: String, containerID: String?) async throws {}

    func closeProcessStdin(id: String, containerID: String?) async throws {}

    func up(name: String, mtu: UInt32?) async throws {
        storage.withLock { $0.upRequests.append(name) }
    }

    func down(name: String) async throws {}

    func addressAdd(name: String, address: InterfaceAddress) async throws {
        storage.withLock { $0.addressRequests.append(address) }
    }

    func routeAddLink(name: String, route: LinkRoute) async throws {
        storage.withLock { $0.linkRouteRequests.append(route) }
    }

    func routeAddDefault(name: String, route: DefaultRoute) async throws {
        storage.withLock { $0.defaultRouteRequests.append(route) }
    }

    var dnsRequests: [DNSRequest] {
        storage.withLock { $0.dnsRequests }
    }

    func configureDNS(config: DNS, location: String) async throws {
        storage.withLock { $0.dnsRequests.append(.init(location: location, nameservers: config.nameservers)) }
    }

    func configureHosts(config: Hosts, location: String) async throws {}

    func containerStatistics(containerIDs: [String], categories: StatCategory) async throws -> [ContainerStatistics] {
        []
    }

    func containerProcesses(containerID: String) async throws -> [Int32] {
        storage.withLock {
            $0.processContainerID = containerID
            return $0.processIdentifiers
        }
    }

    func containerProcessInfo(containerID: String) async throws -> [ContainerProcessInfo] {
        storage.withLock {
            $0.processInfoContainerID = containerID
            return $0.processInfo
        }
    }
}

@Suite
struct UpstreamLinuxContainerTests {
    /// A `VirtualMachineManager` that cannot create anything. `LinuxContainer.init`
    /// only stores the manager, so nothing below should reach `create`.
    private struct UnusableVMM: VirtualMachineManager {
        func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
            throw ContainerizationError(.unsupported, message: "test stub: no VM should be created here")
        }
    }

    private static let testRootfs = Containerization.Mount.block(format: "ext4", source: "/tmp/does-not-need-to-exist.ext4", destination: "/")

    @Test func seccompProfileIsValidatedAtInit() throws {
        var config = LinuxContainer.Configuration()
        config.process.arguments = ["/bin/true"]
        config.seccompProfile = .default

        // vmexec ignores spec.linux.seccomp, so a profile without an OCI
        // runtime is a sandbox that does not exist. Rejected at init, before
        // the caller has booted a VM.
        #expect(throws: ContainerizationError.self) {
            _ = try LinuxContainer("seccomp-without-runtime", rootfs: Self.testRootfs, vmm: UnusableVMM(), configuration: config)
        }

        config.ociRuntimePath = "/sbin/runc"
        #expect(throws: Never.self) {
            _ = try LinuxContainer("seccomp-with-runtime", rootfs: Self.testRootfs, vmm: UnusableVMM(), configuration: config)
        }

        // The default is unfiltered, and needs no runtime.
        var unconfined = LinuxContainer.Configuration()
        unconfined.process.arguments = ["/bin/true"]
        #expect(throws: Never.self) {
            _ = try LinuxContainer("no-seccomp", rootfs: Self.testRootfs, vmm: UnusableVMM(), configuration: unconfined)
        }
    }

    /// A custom profile is subject to the same rule as `.default`: `vmexec`
    /// ignores both identically, so neither may be accepted without an OCI
    /// runtime.
    @Test func customSeccompProfileIsValidatedAtInit() throws {
        let profile = LinuxSeccomp(
            defaultAction: .actAllow,
            defaultErrnoRet: nil,
            architectures: [],
            flags: [],
            listenerPath: "",
            listenerMetadata: "",
            syscalls: [
                LinuxSyscall(names: ["mkdir", "mkdirat"], action: .actErrno, errnoRet: 13, args: [])
            ]
        )

        var config = LinuxContainer.Configuration()
        config.process.arguments = ["/bin/true"]
        config.seccompProfile = .profile(profile)

        #expect(throws: ContainerizationError.self) {
            _ = try LinuxContainer("custom-seccomp-without-runtime", rootfs: Self.testRootfs, vmm: UnusableVMM(), configuration: config)
        }

        config.ociRuntimePath = "/sbin/runc"
        #expect(throws: Never.self) {
            _ = try LinuxContainer("custom-seccomp-with-runtime", rootfs: Self.testRootfs, vmm: UnusableVMM(), configuration: config)
        }
    }

    @Test func inferredVMResourcesIncludeConfiguredOverhead() throws {
        let container = try LinuxContainer("inferred-size", rootfs: Self.testRootfs, vmm: UnusableVMM()) { config in
            config.cpus = 2
            config.cpuOverhead = 3
            config.memoryInBytes = 512.mib()
            config.memoryOverhead = 64.mib()
        }
        #expect(container.vm.cpus == 5)
        #expect(container.vm.memoryInBytes == 576.mib())
    }

    @Test func inferredVMResourcesRejectCPUOverflow() throws {
        #expect(throws: ContainerizationError.self) {
            _ = try LinuxContainer("overflow-size", rootfs: Self.testRootfs, vmm: UnusableVMM()) { config in
                config.cpus = Int.max
                config.cpuOverhead = 1
            }
        }
    }

    @Test func vmResourcesDefaults() {
        for resources in [VMResources(), VMResources.default] {
            #expect(resources.cpus == 4)
            #expect(resources.memoryInBytes == 1024.mib())
        }

        let explicit = VMResources(cpus: 2, memoryInBytes: 512.mib())
        #expect(explicit.cpus == 2)
        #expect(explicit.memoryInBytes == 512.mib())
    }

    /// A `VirtualMachineManager` that records the configuration it is handed and
    /// then refuses to boot. `LinuxContainer.create()` builds the `VMConfiguration`
    /// and passes it straight to `vmm.create`, so this captures the VM sizing
    /// without needing a real VM.
    private final class StubVMM: VirtualMachineManager {
        private let captured = Mutex<VMConfiguration?>(nil)

        /// The configuration `LinuxContainer.create()` asked for, if it got that far.
        var capturedConfiguration: VMConfiguration? {
            captured.withLock { $0 }
        }

        func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
            captured.withLock { $0 = config.configuration }
            throw ContainerizationError(.unsupported, message: "stub")
        }
    }

    @Test func runtimeSpecUsesContainerLimitsNotVMSize() async throws {
        // The OCI cgroup limit comes from the container configuration, the VM size from `vm`.
        let vmm = StubVMM()
        let container = try LinuxContainer(
            "sizing-test",
            rootfs: .block(format: "ext4", source: "/dev/null", destination: "/", options: []),
            vmm: vmm,
            vm: VMResources(cpus: 8, memoryInBytes: 2048.mib())
        ) { config in
            config.process.arguments = ["/bin/true"]
            config.cpus = 2
            config.memoryInBytes = 512.mib()
        }

        let spec = try container.generateRuntimeSpec(for: .containerInit)
        #expect(spec.linux?.resources?.cpu?.quota == 200_000)
        #expect(spec.linux?.resources?.cpu?.period == 100_000)
        #expect(spec.linux?.resources?.memory?.limit == Int64(512.mib()))

        // The VM must be sized from `vm`, with nothing added. Drive `create()` far enough to build the
        // `VMConfiguration` — the stub records it and then throws instead of
        // booting, so the error is expected.
        await #expect(throws: (any Error).self) {
            try await container.create()
        }

        let vmConfig = try #require(vmm.capturedConfiguration)
        #expect(vmConfig.cpus == 8)
        #expect(vmConfig.memoryInBytes == 2048.mib())
    }

    @Test func runtimeSpecCarriesUnifiedResources() throws {
        let container = try LinuxContainer(
            "unified-test",
            rootfs: .block(format: "ext4", source: "/dev/null", destination: "/", options: []),
            vmm: StubVMM()
        ) { config in
            config.process.arguments = ["/bin/true"]
            config.unified = ["memory.oom.group": "1"]
        }

        let spec = try container.generateRuntimeSpec(for: .containerInit)
        #expect(spec.linux?.resources?.unified == ["memory.oom.group": "1"])
        #expect(spec.linux?.resources?.memory?.limit == Int64(1024.mib()))
    }

    @Test func runtimeSpecOmitsEmptyUnifiedResources() throws {
        let container = try LinuxContainer(
            "unified-empty-test",
            rootfs: .block(format: "ext4", source: "/dev/null", destination: "/", options: []),
            vmm: StubVMM()
        ) { config in
            config.process.arguments = ["/bin/true"]
        }

        let spec = try container.generateRuntimeSpec(for: .containerInit)
        #expect(spec.linux?.resources?.unified?.isEmpty ?? true)
    }

    @Test func containerConfigurationDefaultLimits() {
        let viaProperty = LinuxContainer.Configuration()
        let viaInit = LinuxContainer.Configuration(process: LinuxProcessConfiguration(arguments: ["/bin/sh"]))

        for config in [viaProperty, viaInit] {
            #expect(config.cpus == 4)
            #expect(config.memoryInBytes == 1024.mib())
        }
    }

    @Test func podContainerConfigurationDefaultLimits() {
        // A pod container is always capped; a nil `cpus` previously meant no cgroup limit.
        let config = LinuxPod.ContainerConfiguration()
        #expect(config.cpus == 4)
        #expect(config.memoryInBytes == 1024.mib())
    }

    @Test func guestMemoryOverheadIsOptInOnly() {
        // `cctl` adds this at the call site; the library must never apply it itself.
        #expect(VMResources.guestMemoryOverhead == 128.mib())

        let vm = VMResources.default
        let container = LinuxContainer.Configuration()
        #expect(vm.memoryInBytes == container.memoryInBytes)
        #expect(vm.cpus == container.cpus)

        let podContainer = LinuxPod.ContainerConfiguration()
        #expect(vm.memoryInBytes == podContainer.memoryInBytes)
        #expect(vm.cpus == podContainer.cpus)
    }

    /// A pod carries the same rule as a container: `vmexec` ignores
    /// `spec.linux.seccomp`, so a profile without an OCI runtime is rejected
    /// before a VM is booted.
    @Test func podSeccompProfileIsValidatedAtInit() throws {
        #expect(throws: ContainerizationError.self) {
            _ = try LinuxPod("pod-seccomp-without-runtime", vmm: UnusableVMM()) { config in
                config.seccompProfile = .default
            }
        }

        #expect(throws: Never.self) {
            _ = try LinuxPod("pod-seccomp-with-runtime", vmm: UnusableVMM()) { config in
                config.ociRuntimePath = "/sbin/runc"
                config.seccompProfile = .default
            }
        }

        // The default is unfiltered, and needs no runtime.
        #expect(throws: Never.self) {
            _ = try LinuxPod("pod-no-seccomp", vmm: UnusableVMM()) { _ in }
        }
    }

    /// A container's own profile carries the same rule as the pod's, and is
    /// checked when the container is added rather than when the VM boots.
    @Test func podContainerSeccompOverrideIsValidatedAtAdd() async throws {
        let unfilteredPod = try LinuxPod("pod-override-without-runtime", vmm: UnusableVMM()) { _ in }
        await #expect(throws: ContainerizationError.self) {
            try await unfilteredPod.addContainer("c", rootfs: Self.testRootfs) { config in
                config.seccompProfile = .default
            }
        }

        let runcPod = try LinuxPod("pod-override-with-runtime", vmm: UnusableVMM()) { config in
            config.ociRuntimePath = "/sbin/runc"
            config.seccompProfile = .default
        }
        // A container may tighten...
        await #expect(throws: Never.self) {
            try await runcPod.addContainer("filtered", rootfs: Self.testRootfs) { config in
                config.seccompProfile = .default
            }
        }
        // ...or opt out of the pod's profile entirely.
        await #expect(throws: Never.self) {
            try await runcPod.addContainer("unfiltered", rootfs: Self.testRootfs) { config in
                config.seccompProfile = .unconfined
            }
        }
        // Setting nothing inherits the pod's, which needs no extra check.
        await #expect(throws: Never.self) {
            try await runcPod.addContainer("inherited", rootfs: Self.testRootfs) { _ in }
        }
    }

    /// runc cannot create `/dev/console` on the kernel-wide devtmpfs instance,
    /// so the stock `/dev` becomes a tmpfs whenever a runtime is set. Shared by
    /// `LinuxContainer` and `LinuxPod`.
    @Test func ociRuntimeRewritesStockDevMount() {
        let defaults = LinuxContainer.defaultMounts()

        let vmexec = LinuxContainer.mountsForRuntime(defaults, ociRuntimePath: nil, containerID: "c", logger: nil)
        #expect(vmexec.first { $0.destination == "/dev" }?.type == "devtmpfs")

        let runc = LinuxContainer.mountsForRuntime(defaults, ociRuntimePath: "/sbin/runc", containerID: "c", logger: nil)
        let dev = runc.first { $0.destination == "/dev" }
        #expect(dev?.type == "tmpfs")
        #expect(runc.count == defaults.count)

        // A hand-written devtmpfs is the caller's deliberate choice and is left
        // alone.
        let custom = [Containerization.Mount.any(type: "devtmpfs", source: "devtmpfs", destination: "/dev", options: ["mode=777"])]
        let kept = LinuxContainer.mountsForRuntime(custom, ociRuntimePath: "/sbin/runc", containerID: "c", logger: nil)
        #expect(kept.first?.type == "devtmpfs")
    }
}
