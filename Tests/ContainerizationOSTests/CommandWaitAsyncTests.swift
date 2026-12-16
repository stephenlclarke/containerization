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

import ContainerizationOS
import Dispatch
import Foundation
import Testing

@Suite("Command waitAsync tests")
final class CommandWaitAsyncTests {
    private static var hostedStressTestsEnabled: Bool {
        let process = ProcessInfo.processInfo
        let pauseFile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/container-stack/pause-host-tests")
        return process.environment["GITHUB_ACTIONS"] == "true"
            && process.environment["RUNNER_ENVIRONMENT"] == "github-hosted"
            && !FileManager.default.fileExists(atPath: pauseFile.path)
    }

    /// Parks `waitAsync` on far more children than there are CPUs; the Swift
    /// cooperative pool must keep scheduling. The blocking `wait4` variant
    /// held a pool thread per child and starved it.
    @Test(.enabled(if: hostedStressTestsEnabled))
    func poolStaysResponsiveWithManyWaiters() async throws {
        let childCount = max(50, 4 * ProcessInfo.processInfo.processorCount)
        let input = Pipe()
        var commands: [Command] = []
        var launchError: (any Error)?
        do {
            for _ in 0..<childCount {
                var command = Command("/bin/dd", arguments: ["bs=1", "count=1"])
                command.stdin = input.fileHandleForReading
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
        // An independent worker releases each child even when the cooperative
        // pool cannot admit all waiters. A byte per child avoids relying on
        // pipe EOF when the runner has inherited a copy of the write descriptor.
        let grants = Data(repeating: 0, count: commands.count)
        let admitted: Bool = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let success = entered.wait(timeout: .now() + 60) == .success
                defer { try? input.fileHandleForWriting.close() }
                do {
                    try input.fileHandleForWriting.write(contentsOf: grants)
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
