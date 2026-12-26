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
import ContainerizationOCI
import Foundation
import Logging
import SystemPackage
import Testing
@testable import VminitdCore

struct NetworkSysctlScopeTests {
    @Test func sharedNetworkSettingsAreAppliedInVM() {
        var spec = Spec()
        spec.linux = Linux(sysctl: ["net.ipv4.ip_forward": "1", "kernel.shmmax": "1024"])
        #expect(ManagedContainer.vmNetworkSysctls(spec: spec, ociRuntimePath: "/sbin/runc") == ["net.ipv4.ip_forward": "1"])
        #expect(ManagedContainer.vmNetworkSysctls(spec: spec, ociRuntimePath: nil).isEmpty)
    }

    @Test func writesSelectedSysctlAndReportsMissingEntries() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let sysctls = root.appending(path: "net").appending(path: "ipv4")
        let forwarding = sysctls.appending(path: "ip_forward")
        try FileManager.default.createDirectory(at: sysctls, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("0".utf8).write(to: forwarding)
        let log = Logger(label: "NetworkSysctlScopeTests")

        try ManagedContainer.applyNetworkSysctls(["net.ipv4.ip_forward": "1"], root: FilePath(root.path), log: log)
        #expect(try String(contentsOf: forwarding, encoding: .utf8) == "1")
        #expect(throws: (any Error).self) {
            try ManagedContainer.applyNetworkSysctls(["net.ipv4.missing": "1"], root: FilePath(root.path), log: log)
        }
    }

    @Test func rejectsSysctlNamesThatAreNotDottedComponents() {
        let log = Logger(label: "NetworkSysctlScopeTests")
        #expect(throws: (any Error).self) {
            try ManagedContainer.applyNetworkSysctls(["net.ipv4/../ip_forward": "1"], log: log)
        }
    }

    @Test(arguments: ["", "/proc/42/ns/net"])
    func separateNetworkSettingsStayWithRuntime(path: String) {
        var spec = Spec()
        spec.linux = Linux(sysctl: ["net.ipv4.ip_forward": "1"], namespaces: [.init(type: .network, path: path)])
        #expect(ManagedContainer.vmNetworkSysctls(spec: spec, ociRuntimePath: "/sbin/runc").isEmpty)
    }
}
#endif
