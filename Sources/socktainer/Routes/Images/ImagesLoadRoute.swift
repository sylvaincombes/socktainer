import Foundation
import Vapor

struct ImagesLoadRoute: RouteCollection {
    let client: ClientImageProtocol

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/images/load", use: ImagesLoadRoute.handler(client: client))
    }
}

struct RESTImageLoadQuery: Content {
    let quiet: Bool?
    let platform: String?
}

extension ImagesLoadRoute {
    static func handler(client: ClientImageProtocol) -> @Sendable (Request) async throws -> Response {
        { req in
            let query = try req.query.decode(RESTImageLoadQuery.self)
            // `quiet` only silences moby's per-layer progress, of which there is none here: the
            // reply is the closing `Loaded image` frame either way.
            _ = query.quiet

            let platform: Platform
            if let platformString = query.platform, !platformString.isEmpty {
                do {
                    platform = try platformOrThrow(platformString)
                } catch {
                    throw Abort(.badRequest, reason: "invalid platform: \(platformString)")
                }
            } else {
                platform = currentPlatform()
            }

            let response = Response()
            response.headers.add(name: .contentType, value: "application/json")

            response.body = .init(stream: { writer in
                Task {
                    do {
                        let bodyBuffer: ByteBuffer
                        if let data = req.body.data {
                            bodyBuffer = data
                        } else {
                            var collectedBuffer = ByteBufferAllocator().buffer(capacity: 0)
                            for try await chunk in req.body {
                                var chunkBuffer = chunk
                                collectedBuffer.writeBuffer(&chunkBuffer)
                            }
                            bodyBuffer = collectedBuffer
                        }

                        guard bodyBuffer.readableBytes > 0 else {
                            DockerProgressFrame.write(DockerProgressFrame.error("Request body is required"), to: writer)
                            _ = writer.write(.end)
                            return
                        }

                        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

                        defer {
                            try? FileManager.default.removeItem(at: tempDir)
                        }

                        let tarPath = tempDir.appendingPathComponent("images.tar")
                        try Data(buffer: bodyBuffer).write(to: tarPath)

                        guard let appleContainerAppSupportUrl = req.application.storage[AppleContainerAppSupportUrlKey.self] else {
                            DockerProgressFrame.write(DockerProgressFrame.error("AppleContainerAppSupportUrl not configured"), to: writer)
                            _ = writer.write(.end)
                            return
                        }

                        let loadedImages = try await client.load(
                            tarballPath: tarPath, platform: platform, appleContainerAppSupportUrl: appleContainerAppSupportUrl, logger: req.logger)

                        // moby emits one "load" event per loaded image with the digest as
                        // Actor.ID (daemon/containerd/image_exporter.go). Loaded references
                        // come straight from the store, so the digest lookup normally hits;
                        // a miss falls back to the reference.
                        let broadcaster = req.application.storage[EventBroadcasterKey.self]
                        let digestsByReference = broadcaster != nil ? await client.digestsByReference() : [:]

                        for image in ImagesLoadRoute.distinct(loadedImages) {
                            // One frame per image, the `stream` one moby ends a load with: the
                            // Docker CLI prints it as it is. Under the name Docker shows it by.
                            DockerProgressFrame.write(
                                DockerProgressFrame.stream("Loaded image: \(ImageListFilter.familiarize(image))\n"), to: writer)
                            if let broadcaster {
                                let actorId = digestsByReference[image] ?? image
                                await broadcaster.broadcast(
                                    DockerEvent.make(
                                        type: "image", action: "load", actorID: actorId,
                                        attributes: ["name": actorId]))
                            }
                        }

                        _ = writer.write(.end)
                    } catch {
                        req.logger.error("Failed to load images: \(error)")
                        DockerProgressFrame.write(DockerProgressFrame.error(String(describing: error)), to: writer)
                        _ = writer.write(.end)
                    }
                }
            })

            return response
        }
    }
}

extension ImagesLoadRoute {
    /// Each loaded reference once, in order: the store reports a multi-platform image once per
    /// manifest, which printed the same line, and sent the same event, that many times.
    static func distinct(_ references: [String]) -> [String] {
        var seen = Set<String>()
        return references.filter { seen.insert($0).inserted }
    }
}
