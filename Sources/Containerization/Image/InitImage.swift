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
import ContainerizationOCI
import Crypto
import Foundation

/// Data representing the image to use as the root filesystem for a virtual machine.
/// Typically this image would contain the guest agent used to facilitate container
/// workloads, as well as any extras that may be useful to have in the guest.
public struct InitImage: Sendable {
    public var name: String { image.reference }

    let image: Image

    public init(image: Image) {
        self.image = image
    }
}

extension InitImage {
    /// Unpack the initial filesystem for the desired platform at a given path.
    public func initBlock(at: URL, for platform: SystemPlatform) async throws -> Mount {
        let unpacker = EXT4Unpacker(capacityInBytes: 512.mib())
        var fs = try await unpacker.unpack(self.image, for: platform.ociPlatform(), at: at)
        fs.options = ["ro"]
        return fs
    }

    /// Create a new InitImage with the reference as the name.
    /// The `rootfs` parameter must be a tar.gz file whose contents make up the filesystem for the image.
    public static func create(
        reference: String, rootfs: URL, platform: Platform,
        labels: [String: String] = [:], imageStore: ImageStore, contentStore: ContentStore
    ) async throws -> InitImage {

        let indexDescriptorStore = AsyncStore<Descriptor>()
        try await contentStore.ingest { dir in
            let writer = try ContentWriter(for: dir)
            var result = try writer.create(from: rootfs)
            let layerDescriptor = Descriptor(mediaType: ContainerizationOCI.MediaTypes.imageLayerGzip, digest: result.digest.digestString, size: result.size)

            // Hash the staged blob so the DiffID describes the same bytes we publish.
            let diffID = try uncompressedLayerDigest(at: dir.appendingPathComponent(result.digest.encoded))
            let rootfsConfig = ContainerizationOCI.Rootfs(type: "layers", diffIDs: [diffID])
            let runtimeConfig = ContainerizationOCI.ImageConfig(labels: labels)
            let imageConfig = ContainerizationOCI.Image(architecture: platform.architecture, os: platform.os, config: runtimeConfig, rootfs: rootfsConfig)
            result = try writer.create(from: imageConfig)
            let configDescriptor = Descriptor(mediaType: ContainerizationOCI.MediaTypes.imageConfig, digest: result.digest.digestString, size: result.size)

            let manifest = Manifest(config: configDescriptor, layers: [layerDescriptor])
            result = try writer.create(from: manifest)
            let manifestDescriptor = Descriptor(mediaType: ContainerizationOCI.MediaTypes.imageManifest, digest: result.digest.digestString, size: result.size, platform: platform)

            let index = ContainerizationOCI.Index(manifests: [manifestDescriptor])
            result = try writer.create(from: index)

            let indexDescriptor = Descriptor(mediaType: ContainerizationOCI.MediaTypes.index, digest: result.digest.digestString, size: result.size)
            await indexDescriptorStore.set(indexDescriptor)

        }

        guard let indexDescriptor = await indexDescriptorStore.get() else {
            throw ContainerizationError(.notFound, message: "image for \(reference) not found")
        }

        let description = Image.Description(reference: reference, descriptor: indexDescriptor)
        let image = try await imageStore.create(description: description)
        return InitImage(image: image)
    }

    private static func uncompressedLayerDigest(at url: URL) throws -> String {
        let reader = try ArchiveReader(format: .raw, filter: .gzip, file: url)
        var iterator = reader.makeStreamingIterator()
        guard let (_, stream) = iterator.next() else {
            try reader.throwIfStreamFailed()
            throw ContainerizationError(.invalidArgument, message: "missing gzip layer content")
        }
        var hasher = SHA256()
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        try bytes.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else {
                throw ContainerizationError(.internalError, message: "missing digest buffer")
            }
            while true {
                let count = stream.read(base, maxLength: buffer.count)
                guard count >= 0 else {
                    throw ContainerizationError(.invalidArgument, message: "cannot decompress rootfs layer")
                }
                if count == 0 { break }
                hasher.update(data: UnsafeRawBufferPointer(start: base, count: count))
            }
        }
        return hasher.finalize().digestString
    }
}
