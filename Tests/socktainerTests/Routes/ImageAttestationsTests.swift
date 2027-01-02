import ContainerizationOCI
import Foundation
import Testing

@testable import socktainer

/// `GET /images/{name}/attestations`: the statements of the attestation manifests that point
/// at the platform's image manifest.
struct ImageAttestationsTests {
    private let arm = Descriptor(mediaType: MediaTypes.imageManifest, digest: "sha256:arm", size: 1, platform: Platform(arch: "arm64", os: "linux", variant: "v8"))
    private let amd = Descriptor(mediaType: MediaTypes.imageManifest, digest: "sha256:amd", size: 1, platform: Platform(arch: "amd64", os: "linux"))

    private func attestation(_ digest: String, about subject: String) -> Descriptor {
        Descriptor(
            mediaType: MediaTypes.imageManifest, digest: digest, size: 1,
            annotations: ["vnd.docker.reference.type": "attestation-manifest", "vnd.docker.reference.digest": subject],
            platform: Platform(arch: "unknown", os: "unknown"))
    }

    private func layer(_ digest: String, _ predicateType: String?) -> Descriptor {
        Descriptor(mediaType: "application/vnd.in-toto+json", digest: digest, size: 2, annotations: predicateType.map { ["in-toto.io/predicate-type": $0] })
    }

    private func statements(types: [String] = [], bodies: Bool = false, blobs: [String: String] = ["sha256:prov": #"{"_type":"x"}"#, "sha256:sbom": "{}"]) async throws
        -> [ImageAttestationsRoute.Statement]
    {
        let manifests = [arm, amd, attestation("sha256:att-arm", about: "sha256:arm"), attestation("sha256:att-amd", about: "sha256:amd")]
        let stored = [
            "sha256:att-arm": Manifest(
                config: layer("sha256:cfg", nil),
                layers: [layer("sha256:prov", "https://slsa.dev/provenance/v1"), layer("sha256:sbom", "https://spdx.dev/Document"), layer("sha256:other", nil)])
        ]
        return try await ImageAttestationsRoute.statements(
            about: "sha256:arm", in: manifests, types: types, includeBodies: bodies, manifest: { stored[$0] }, blob: { blobs[$0].map { Data($0.utf8) } })
    }

    @Test func aRepeatedParameterGivesEachValueAndAJSONPlatformStaysWhole() {
        let url = "/images/alpine/attestations?type=a&type=b&platform=%7B%22os%22%3A%22linux%22%2C%22architecture%22%3A%22arm64%22%7D"
        #expect(ImageAttestationsRoute.values(of: "type", in: url) == ["a", "b"])
        #expect(ImageAttestationsRoute.values(of: "platform", in: url) == [#"{"os":"linux","architecture":"arm64"}"#], "not split on its comma")
        #expect(ImageAttestationsRoute.values(of: "statement", in: url).isEmpty)
    }

    @Test func theImageManifestIsThePlatformsAndNeverAnAttestation() {
        let manifests = [attestation("sha256:att-arm", about: "sha256:arm"), amd, arm]
        #expect(ImageAttestationsRoute.imageManifest(for: Platform(arch: "arm64", os: "linux"), in: manifests)?.digest == "sha256:arm")
        #expect(ImageAttestationsRoute.imageManifest(for: Platform(arch: "amd64", os: "linux"), in: manifests)?.digest == "sha256:amd")
        #expect(ImageAttestationsRoute.imageManifest(for: Platform(arch: "s390x", os: "linux"), in: manifests) == nil)
    }

    @Test func onlyTheStatementsAboutThatManifestInLayerOrder() async throws {
        let found = try await statements()
        #expect(found.map(\.descriptor.digest) == ["sha256:prov", "sha256:sbom"], "a layer without a predicate type is not a statement")
        #expect(found.map(\.predicateType) == ["https://slsa.dev/provenance/v1", "https://spdx.dev/Document"])
        #expect(found.allSatisfy { $0.body == nil }, "bodies are not read unless asked for")
    }

    @Test func typeKeepsAnyOfThePredicateTypes() async throws {
        #expect(try await statements(types: ["https://spdx.dev/Document"]).map(\.descriptor.digest) == ["sha256:sbom"])
        #expect(try await statements(types: ["nope"]).isEmpty)
    }

    @Test func statementCarriesTheStoredBody() async throws {
        let entry = try ImageAttestationsRoute.json(try #require(try await statements(bodies: true).first))
        #expect(entry["PredicateType"] as? String == "https://slsa.dev/provenance/v1")
        #expect((entry["Statement"] as? [String: String]) == ["_type": "x"])
        #expect((entry["Descriptor"] as? [String: Any])?["digest"] as? String == "sha256:prov")
        #expect(try ImageAttestationsRoute.json(try #require(try await statements().first))["Statement"] == nil)
    }

    @Test func whatIsNotInTheStoreIsSkipped() async throws {
        #expect(try await statements(bodies: true, blobs: ["sha256:sbom": "{}"]).map(\.descriptor.digest) == ["sha256:sbom"])
        let none = try await ImageAttestationsRoute.statements(
            about: "sha256:amd", in: [amd, attestation("sha256:att-amd", about: "sha256:amd")], types: [], includeBodies: false, manifest: { _ in nil },
            blob: { _ in nil })
        #expect(none.isEmpty, "an image pulled without its attestation manifest has none to report")
    }

    // MARK: - Fetched at pull time

    @Test func theAttestationToFetchIsThePulledPlatformsByDigest() {
        let manifests = [arm, amd, attestation("sha256:att-arm", about: "sha256:arm"), attestation("sha256:att-amd", about: "sha256:amd")]
        let arm64 = Platform(arch: "arm64", os: "linux")
        #expect(PulledAttestations.reference(of: "docker.io/library/alpine:latest", platform: arm64, manifests: manifests) == "docker.io/library/alpine@sha256:att-arm")
        #expect(
            PulledAttestations.reference(of: "localhost:5000/team/app:v1", platform: Platform(arch: "amd64", os: "linux"), manifests: manifests)
                == "localhost:5000/team/app@sha256:att-amd", "a registry port is not taken for a tag")
    }

    @Test func nothingToFetchForAnImagePublishedWithoutAttestations() {
        #expect(PulledAttestations.reference(of: "docker.io/library/alpine:latest", platform: Platform(arch: "arm64", os: "linux"), manifests: [arm, amd]) == nil)
        #expect(
            PulledAttestations.reference(
                of: "docker.io/library/alpine:latest", platform: Platform(arch: "arm64", os: "linux"), manifests: [arm, attestation("sha256:att-amd", about: "sha256:amd")])
                == nil, "another platform's attestation is not this one's")
    }
}
