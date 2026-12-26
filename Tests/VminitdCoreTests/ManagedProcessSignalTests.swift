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

import ContainerizationError
import ContainerizationOCI
import Logging
import Testing

@testable import VminitdCore

struct ManagedProcessSignalTests {
    @Test func exitedProcessDoesNotRequireSignalDescriptor() throws {
        #expect(try ManagedProcess.signalDescriptor(descriptor: nil, hasExited: true) == nil)
    }

    @Test func runningProcessRequiresSignalDescriptor() {
        #expect(throws: ContainerizationError.self) {
            try ManagedProcess.signalDescriptor(descriptor: nil, hasExited: false)
        }
    }

    @Test func runningProcessReturnsSignalDescriptor() throws {
        #expect(try ManagedProcess.signalDescriptor(descriptor: 42, hasExited: false) == 42)
    }

    @Test func rootProcessRejectsUnsupportedStdinBeforeCreatingResources() async {
        let state = Initd.State()
        let stdio = HostStdio(stdin: 42, stdout: nil, stderr: nil, terminal: false)
        let error = await #expect(throws: ContainerizationError.self) {
            try await state.createRootProcess(
                id: "test-root-stdin",
                stdio: stdio,
                process: ContainerizationOCI.Process(),
                resources: nil,
                log: Logger(label: "ManagedProcessSignalTests")
            )
        }
        #expect(error?.code == .invalidArgument)
    }

    @Test func unknownRootProcessHasNoLifecycleOperations() async {
        let state = Initd.State()
        let id = "missing-root-process"
        await #expect(throws: ContainerizationError.self) { try await state.startRootProcess(id: id) }
        await #expect(throws: ContainerizationError.self) { try await state.waitRootProcess(id: id) }
        await #expect(throws: ContainerizationError.self) { try await state.killRootProcess(id: id, signal: 0) }
        await #expect(throws: ContainerizationError.self) { try await state.deleteRootProcess(id: id) }
    }

}

#endif
