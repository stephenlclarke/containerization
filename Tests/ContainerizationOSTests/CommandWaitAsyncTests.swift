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

import ContainerizationOS
import Dispatch
import Foundation
import Testing

@Suite("Command waitAsync tests")
final class CommandWaitAsyncTests {
    private static var stressTestsEnabled: Bool {
        let process = ProcessInfo.processInfo
        let pauseFile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/container-stack/pause-host-tests")
        let runner = process.environment["RUNNER_ENVIRONMENT"]
        let dedicatedMac =
            runner == "self-hosted"
            && process.environment["RUNNER_NAME"] == "containerization-mbp"
            && process.environment["GITHUB_REPOSITORY"] == "stephenlclarke/containerization"
            && process.environment["RUNNER_OS"] == "macOS"
        guard !FileManager.default.fileExists(atPath: pauseFile.path) else { return false }
        if process.environment["GITHUB_ACTIONS"] == "true" {
            return runner == "github-hosted" || dedicatedMac
        }
        // Local qualification runs this case separately, before the remaining test suites.
        return process.environment["CONTAINERIZATION_RUN_SCHEDULER_STRESS"] == "1"
    }

    /// Parks `waitAsync` on far more children than there are CPUs; the Swift
    /// cooperative pool must keep scheduling. The blocking `wait4` variant
    /// held a pool thread per child and starved it.
    @Test(.enabled(if: stressTestsEnabled))
    func poolStaysResponsiveWithManyWaiters() async throws {
        let childCount = max(50, 4 * ProcessInfo.processInfo.processorCount)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let release = directory.appendingPathComponent("release")
        var commands: [Command] = []
        var launchError: (any Error)?
        do {
            for _ in 0..<childCount {
                let command = Command(
                    "/bin/sh",
                    arguments: [
                        "-c",
                        #"i=0; while [ "$i" -lt 30 ]; do [ -f "$1" ] && exit 0; sleep 1; i=$((i+1)); done; exit 124"#,
                        "wait-fixture", release.path,
                    ])
                try command.start()
                commands.append(command)
            }
        } catch {
            launchError = error
        }

        let entered = DispatchGroup()
        let waits = commands.map { command in
            entered.enter()
            return Task {
                entered.leave()
                return try await command.waitAsync()
            }
        }
        // Release children from an independent thread. They also exit on their
        // own if the runner stalls before the release marker can be written.
        let admitted: Bool = try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                let success = entered.wait(timeout: .now() + 15) == .success
                do {
                    try Data().write(to: release)
                    continuation.resume(returning: success)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        for wait in waits {
            #expect(try await wait.value == 0)
        }
        if let launchError {
            throw launchError
        }
        #expect(admitted)
    }

    @Test func returnsExitStatus() async throws {
        let command = Command("/bin/sh", arguments: ["-c", "exit 42"])
        try command.start()
        #expect(try await command.waitAsync() == 42)
    }
}
