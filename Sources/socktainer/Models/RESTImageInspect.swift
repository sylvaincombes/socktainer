import Vapor

extension KeyedEncodingContainer {
    fileprivate mutating func encodeNullable<T: Encodable>(_ value: T?, forKey key: Key) throws {
        if let value {
            try encode(value, forKey: key)
        } else {
            try encodeNil(forKey: key)
        }
    }
}

/// An OCI descriptor. Like moby's, it leaves out the fields it has no value for (`urls`,
/// `data`, `artifactType`, a `platform` on an index…) instead of sending them as null.
struct OCIDescriptor: Content {
    let mediaType: String?
    let digest: String?
    let size: Int64?
    let urls: [String]?
    let annotations: [String: String]?
    let data: String?
    let platform: OCIPlatform?
    let artifactType: String?

    struct OCIPlatform: Content {
        let architecture: String?
        let os: String?
        let osVersion: String?
        let osFeatures: [String]?
        let variant: String?

        enum CodingKeys: String, CodingKey {
            case architecture
            case os
            case osVersion
            case osFeatures
            case variant
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(architecture, forKey: .architecture)
            try container.encodeIfPresent(os, forKey: .os)
            try container.encodeIfPresent(osVersion, forKey: .osVersion)
            try container.encodeIfPresent(osFeatures, forKey: .osFeatures)
            try container.encodeIfPresent(variant, forKey: .variant)
        }
    }

    enum CodingKeys: String, CodingKey {
        case mediaType
        case digest
        case size
        case urls
        case annotations
        case data
        case platform
        case artifactType
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(mediaType, forKey: .mediaType)
        try container.encodeIfPresent(digest, forKey: .digest)
        try container.encodeIfPresent(size, forKey: .size)
        try container.encodeIfPresent(urls, forKey: .urls)
        try container.encodeIfPresent(annotations, forKey: .annotations)
        try container.encodeIfPresent(data, forKey: .data)
        try container.encodeIfPresent(platform, forKey: .platform)
        try container.encodeIfPresent(artifactType, forKey: .artifactType)
    }
}

struct ImageManifestSummary: Content {
    let ID: String?
    let Descriptor: OCIDescriptor?
    let Available: Bool?
    let Kind: String?
    let Size: ImageManifestSize?
    let ImageData: ImageManifestData?
    let AttestationData: AttestationManifestData?

    struct ImageManifestSize: Content {
        let Total: Int64?
        let Content: Int64?

        enum CodingKeys: String, CodingKey {
            case Total
            case Content
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeNullable(Total, forKey: .Total)
            try container.encodeNullable(Content, forKey: .Content)
        }
    }

    struct ImageManifestData: Content {
        let Platform: OCIDescriptor.OCIPlatform?
        let Containers: [String]
        let Size: ImageManifestImageSize

        enum CodingKeys: String, CodingKey {
            case Platform
            case Containers
            case Size
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeNullable(Platform, forKey: .Platform)
            try container.encode(Containers, forKey: .Containers)
            try container.encode(Size, forKey: .Size)
        }

        struct ImageManifestImageSize: Content {
            let Unpacked: Int64?

            enum CodingKeys: String, CodingKey {
                case Unpacked
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeNullable(Unpacked, forKey: .Unpacked)
            }
        }
    }

    struct AttestationManifestData: Content {
        let For: String
    }

    enum CodingKeys: String, CodingKey {
        case ID
        case Descriptor
        case Available
        case Kind
        case Size
        case ImageData
        case AttestationData
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeNullable(ID, forKey: .ID)
        try container.encodeNullable(Descriptor, forKey: .Descriptor)
        try container.encodeNullable(Available, forKey: .Available)
        try container.encodeNullable(Kind, forKey: .Kind)
        try container.encodeNullable(Size, forKey: .Size)
        // One or the other, by kind; moby leaves the other key out.
        try container.encodeIfPresent(ImageData, forKey: .ImageData)
        try container.encodeIfPresent(AttestationData, forKey: .AttestationData)
    }
}

struct ImageConfig: Content {
    let User: String?
    let ExposedPorts: [String: [String: String]]?
    let Env: [String]?
    let Cmd: [String]?
    let Healthcheck: HealthConfig?
    let ArgsEscaped: Bool?
    let Volumes: [String: [String: String]]?
    let WorkingDir: String?
    let Entrypoint: [String]?
    let OnBuild: [String]?
    let Labels: [String: String]?
    let StopSignal: String?
    let Shell: [String]?

    enum CodingKeys: String, CodingKey {
        case User
        case ExposedPorts
        case Env
        case Cmd
        case Healthcheck
        case ArgsEscaped
        case Volumes
        case WorkingDir
        case Entrypoint
        case OnBuild
        case Labels
        case StopSignal
        case Shell
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        // moby leaves out what an image does not set, strings included.
        try container.encodeIfPresent(User.flatMap { $0.isEmpty ? nil : $0 }, forKey: .User)
        try container.encodeIfPresent(ExposedPorts.flatMap { $0.isEmpty ? nil : $0 }, forKey: .ExposedPorts)
        try container.encodeIfPresent(Env.flatMap { $0.isEmpty ? nil : $0 }, forKey: .Env)
        try container.encodeIfPresent(Cmd.flatMap { $0.isEmpty ? nil : $0 }, forKey: .Cmd)
        try container.encodeIfPresent(Healthcheck, forKey: .Healthcheck)
        try container.encodeIfPresent(ArgsEscaped, forKey: .ArgsEscaped)
        try container.encodeIfPresent(Volumes.flatMap { $0.isEmpty ? nil : $0 }, forKey: .Volumes)
        try container.encodeIfPresent(WorkingDir.flatMap { $0.isEmpty ? nil : $0 }, forKey: .WorkingDir)
        try container.encodeIfPresent(Entrypoint.flatMap { $0.isEmpty ? nil : $0 }, forKey: .Entrypoint)
        try container.encodeIfPresent(OnBuild.flatMap { $0.isEmpty ? nil : $0 }, forKey: .OnBuild)
        try container.encodeIfPresent(Labels.flatMap { $0.isEmpty ? nil : $0 }, forKey: .Labels)
        try container.encodeIfPresent(StopSignal, forKey: .StopSignal)
        try container.encodeIfPresent(Shell.flatMap { $0.isEmpty ? nil : $0 }, forKey: .Shell)
    }
}

struct HealthConfig: Content {
    let Test: [String]?
    let Interval: Int64?
    let Timeout: Int64?
    let Retries: Int?
    let StartPeriod: Int64?
    let StartInterval: Int64?

    enum CodingKeys: String, CodingKey {
        case Test
        case Interval
        case Timeout
        case Retries
        case StartPeriod
        case StartInterval
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeNullable(Test, forKey: .Test)
        try container.encodeNullable(Interval, forKey: .Interval)
        try container.encodeNullable(Timeout, forKey: .Timeout)
        try container.encodeNullable(Retries, forKey: .Retries)
        try container.encodeNullable(StartPeriod, forKey: .StartPeriod)
        try container.encodeNullable(StartInterval, forKey: .StartInterval)
    }
}

struct DriverData: Content {
    let Name: String
    let Data: [String: String]
}

struct RootFS: Content {
    // Using custom CodingKeys to map Swift property name to JSON key
    enum CodingKeys: String, CodingKey {
        case rootfsType = "Type"
        case Layers
    }

    let rootfsType: String
    let Layers: [String]?

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(rootfsType, forKey: .rootfsType)
        try container.encodeNullable(Layers, forKey: .Layers)
    }
}

struct ImageMetadata: Content {
    let LastTagTime: String?

    /// What Docker sends for a time it does not know: Go's zero time.
    static let unknownTime = "0001-01-01T00:00:00Z"

    enum CodingKeys: String, CodingKey {
        case LastTagTime
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        // Always a time, as in moby's reply: the image store keeps none per tag, so the
        // zero time says "unknown" the way Docker does, where null made clients that
        // parse the field as a time special-case it.
        try container.encode(LastTagTime ?? Self.unknownTime, forKey: .LastTagTime)
    }
}

/// Where an image comes from (API 1.53). Only a pull is known here.
struct ImageIdentity: Content {
    struct PullSource: Content {
        let Repository: String
    }
    let Pull: [PullSource]
}

struct RESTImageInspect: Content {
    let Id: String
    let Descriptor: OCIDescriptor?
    let Manifests: [ImageManifestSummary]?
    let RepoTags: [String]
    let RepoDigests: [String]
    let Parent: String
    let Comment: String
    let Created: String?
    let DockerVersion: String
    let Author: String
    let Config: ImageConfig?
    let Architecture: String
    let Variant: String?
    let Os: String
    let OsVersion: String?
    let Size: Int64
    let GraphDriver: DriverData?
    let RootFS: RootFS?
    let Metadata: ImageMetadata?
    var Identity: ImageIdentity? = nil

    enum CodingKeys: String, CodingKey {
        case Id
        case Descriptor
        case Manifests
        case RepoTags
        case RepoDigests
        case Parent
        case Comment
        case Created
        case DockerVersion
        case Author
        case Config
        case Architecture
        case Variant
        case Os
        case OsVersion
        case Size
        case GraphDriver
        case RootFS
        case Metadata
        case Identity
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Id, forKey: .Id)
        // moby's reply: what the image does not have is left out, not sent as null or "".
        let present = { (text: String?) in text.flatMap { $0.isEmpty ? nil : $0 } }
        try container.encodeIfPresent(Descriptor, forKey: .Descriptor)
        try container.encodeIfPresent(Manifests, forKey: .Manifests)
        try container.encode(RepoTags, forKey: .RepoTags)
        try container.encode(RepoDigests, forKey: .RepoDigests)
        try container.encodeIfPresent(present(Parent), forKey: .Parent)
        try container.encodeIfPresent(present(Comment), forKey: .Comment)
        try container.encodeIfPresent(Created, forKey: .Created)
        try container.encodeIfPresent(present(DockerVersion), forKey: .DockerVersion)
        try container.encodeIfPresent(present(Author), forKey: .Author)
        try container.encodeIfPresent(Config, forKey: .Config)
        try container.encode(Architecture, forKey: .Architecture)
        try container.encodeIfPresent(present(Variant), forKey: .Variant)
        try container.encode(Os, forKey: .Os)
        try container.encodeIfPresent(present(OsVersion), forKey: .OsVersion)
        try container.encode(Size, forKey: .Size)
        try container.encodeIfPresent(GraphDriver, forKey: .GraphDriver)
        try container.encodeIfPresent(RootFS, forKey: .RootFS)
        try container.encodeIfPresent(Metadata, forKey: .Metadata)
        try container.encodeIfPresent(Identity, forKey: .Identity)
    }
}
