import ContainerAPIClient
import ContainerImagesServiceClient
import ContainerPersistence
import ContainerizationOCI
import Foundation
import Vapor

/// `GET /images/{name}/attestations` (API 1.57): the in-toto statements attached to an image
/// for a platform, such as the provenance and SBOM BuildKit publishes with it.
///
/// They live beside the image in its index: an attestation manifest is an entry annotated
/// `vnd.docker.reference.type = attestation-manifest` and `vnd.docker.reference.digest = <the
/// image manifest it is about>`, and each of its layers is one statement, whose predicate type
/// is in the layer's `in-toto.io/predicate-type` annotation.
struct ImageAttestationsRoute: RouteCollection {
    let systemConfig: ContainerSystemConfig

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(
            .GET, pattern: "/images/{name:.*}/attestations", use: ImageAttestationsRoute.handler(systemConfig: systemConfig))
    }
}

extension ImageAttestationsRoute {
    static let referenceTypeAnnotation = "vnd.docker.reference.type"
    static let referenceDigestAnnotation = "vnd.docker.reference.digest"
    static let predicateTypeAnnotation = "in-toto.io/predicate-type"

    /// One statement: its layer's descriptor, its predicate type and, when asked for, its body.
    struct Statement {
        let descriptor: Descriptor
        let predicateType: String
        /// The verbatim in-toto statement, as stored.
        let body: Data?
    }

    static func handler(systemConfig: ContainerSystemConfig) -> @Sendable (Request) async throws -> Response {
        { req in
            guard let refOrId = req.parameters.get("name") else {
                throw Abort(.badRequest, reason: "Missing image name parameter")
            }
            // `platform` is an array on the wire, of which only one value is accepted.
            let platforms = Self.values(of: "platform", in: req.url.string)
            guard platforms.count <= 1 else {
                throw Abort(.badRequest, reason: "multiple platform values are not supported")
            }
            let requested: Platform?
            do {
                requested = try requestedPlatform(platforms.first)
            } catch {
                throw Abort(.badRequest, reason: "invalid platform: \(platforms.first ?? "")")
            }
            let types = Self.values(of: "type", in: req.url.string)
            let includeStatement = MobyBool.queryValue(req.query["statement"] as String?)

            let resolved: ImageIDResolver.Resolved
            do {
                resolved = try await ImageIDResolver.resolve(refOrId, containerSystemConfig: systemConfig)
            } catch {
                throw Abort(.notFound, reason: "No such image: \(refOrId)")
            }
            let index = try await resolved.image.index()
            let platform = requestedOrDefaultPlatform(requested ?? resolved.platform)
            // The index lists every platform the image was published for; only those pulled are here.
            let store = RemoteContentStoreClient()
            guard let imageManifest = Self.imageManifest(for: platform, in: index.manifests),
                try await store.get(digest: imageManifest.digest) != nil
            else {
                throw Abort(.notFound, reason: "no manifest found for platform \(platform.description) in image \(refOrId)")
            }

            let statements = try await Self.statements(
                about: imageManifest.digest, in: index.manifests, types: types, includeBodies: includeStatement,
                manifest: { try await store.get(digest: $0) },
                blob: { try await store.get(digest: $0)?.data() })

            let body = try JSONSerialization.data(withJSONObject: try statements.map(Self.json), options: [.withoutEscapingSlashes])
            let response = Response(status: .ok, body: .init(data: body))
            response.headers.replaceOrAdd(name: .contentType, value: "application/json")
            return response
        }
    }

    /// Every value of a repeated query parameter. Vapor's own array decoding also splits a
    /// value on its commas, which a JSON platform has.
    static func values(of name: String, in url: String) -> [String] {
        (URLComponents(string: url)?.queryItems ?? []).filter { $0.name == name }.compactMap(\.value).filter { !$0.isEmpty }
    }

    /// The manifest of the image itself for `platform`: not one of its attestation manifests.
    static func imageManifest(for platform: Platform, in manifests: [Descriptor]) -> Descriptor? {
        manifests.first { descriptor in
            descriptor.annotations?[referenceTypeAnnotation] == nil && descriptor.platform?.os == platform.os
                && descriptor.platform?.architecture == platform.architecture
                && (platform.variant == nil || descriptor.platform?.variant == nil || descriptor.platform?.variant == platform.variant)
        }
    }

    /// The statements attached to the image manifest `digest`, in index and layer order. With
    /// `types`, only those of one of these predicate types. A manifest or a body that is not in
    /// the store (an image pulled without its attestations) is skipped, not an error.
    static func statements(
        about digest: String, in manifests: [Descriptor], types: [String], includeBodies: Bool,
        manifest: (String) async throws -> Manifest?, blob: (String) async throws -> Data?
    ) async throws -> [Statement] {
        var statements: [Statement] = []
        for descriptor in manifests
        where descriptor.annotations?[referenceTypeAnnotation] == "attestation-manifest"
            && descriptor.annotations?[referenceDigestAnnotation] == digest
        {
            guard let attestation = try await manifest(descriptor.digest) else { continue }
            for layer in attestation.layers {
                guard let predicateType = layer.annotations?[predicateTypeAnnotation], types.isEmpty || types.contains(predicateType) else { continue }
                var body: Data?
                if includeBodies {
                    guard let stored = try await blob(layer.digest) else { continue }
                    body = stored
                }
                statements.append(Statement(descriptor: layer, predicateType: predicateType, body: body))
            }
        }
        return statements
    }

    /// moby's `AttestationStatement`: `Statement` only when its body was asked for.
    static func json(_ statement: Statement) throws -> [String: Any] {
        var descriptor: [String: Any] = [
            "mediaType": statement.descriptor.mediaType, "digest": statement.descriptor.digest, "size": statement.descriptor.size,
        ]
        if let annotations = statement.descriptor.annotations, !annotations.isEmpty { descriptor["annotations"] = annotations }
        var entry: [String: Any] = ["Descriptor": descriptor, "PredicateType": statement.predicateType]
        if let body = statement.body {
            entry["Statement"] = try JSONSerialization.jsonObject(with: body)
        }
        return entry
    }
}

/// Brings the attestations of a pulled image into the store, as dockerd's pull does.
///
/// Apple container pulls the manifest of one platform and leaves the attestation manifest
/// that goes with it (an index entry of platform `unknown/unknown`) in the registry. It is
/// fetched here by its digest, under a reference that is removed at once: the image's own
/// index names the manifest, so its content stays as long as the image does.
enum PulledAttestations {
    static let anyPlatform = Platform(arch: "unknown", os: "unknown")

    /// `repository@digest` of the attestation manifest about `platform`'s image manifest; nil
    /// when the image was published without one.
    static func reference(of image: String, platform: Platform, manifests: [Descriptor]) -> String? {
        guard let imageManifest = ImageAttestationsRoute.imageManifest(for: platform, in: manifests),
            let attestation = manifests.first(where: {
                $0.annotations?[ImageAttestationsRoute.referenceTypeAnnotation] == "attestation-manifest"
                    && $0.annotations?[ImageAttestationsRoute.referenceDigestAnnotation] == imageManifest.digest
            }),
            let parsed = try? Reference.parse(image)
        else { return nil }
        return parsed.name + "@" + attestation.digest
    }

    /// Never fails the pull it follows: an image without its attestations is what was there
    /// before. Nothing is fetched when the manifest is in the store already.
    static func fetch(for image: ClientImage, reference: String, platform: Platform, scheme: RequestScheme, containerSystemConfig: ContainerSystemConfig, logger: Logger) async {
        do {
            guard let attestation = self.reference(of: reference, platform: platform, manifests: try await image.index().manifests),
                let digest = attestation.split(separator: "@").last,
                try await RemoteContentStoreClient().get(digest: String(digest)) == nil
            else { return }
            let fetched = try await ClientImage.pull(
                reference: attestation, platform: anyPlatform, scheme: scheme, containerSystemConfig: containerSystemConfig, progressUpdate: nil)
            try await ClientImage.delete(reference: fetched.reference)
        } catch {
            logger.debug("attestations of \(reference) not fetched: \(error)")
        }
    }
}
