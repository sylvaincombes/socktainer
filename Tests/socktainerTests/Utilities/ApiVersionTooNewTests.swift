import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// A request pinned to an API version above the maximum is refused with 400, as by dockerd
/// (issue #628).
struct ApiVersionTooNewTests {
    private func refusal(_ path: String) -> Abort? {
        RegexRoutingMiddleware.refusal(forPath: path, maximumVersion: "1.51")
    }

    @Test(arguments: ["/v1.52/version", "/v9.99/containers/json", "/v2.0/_ping", "/v1.100/info", "/v1.52"])
    func aNewerVersionIsRefused(path: String) {
        let abort = refusal(path)
        #expect(abort?.status == .badRequest)
        #expect(abort?.reason.contains("is too new. Maximum supported API version is 1.51") == true)
    }

    @Test(arguments: ["/v1.51/version", "/v1.32/containers/json", "/v1.9/info", "/v0.1/_ping", "/version", "/_ping", "/volumes/v9.99", "/vendor/x", "/v1/x", "/vx.y/z"])
    func everythingElseIsRouted(path: String) {
        #expect(refusal(path) == nil)
    }

    @Test(arguments: ["/v1.31/version", "/v1.9/containers/json", "/v0.1/_ping"])
    func anOlderVersionThanTheMinimumIsRefused(path: String) {
        let abort = RegexRoutingMiddleware.refusal(forPath: path, maximumVersion: "1.51", minimumVersion: "1.32")
        #expect(abort?.status == .badRequest)
        #expect(abort?.reason.contains("is too old. Minimum supported API version is 1.32") == true)
    }

    @Test(arguments: ["/v1.32/version", "/v1.40/containers/json", "/v1.51/_ping", "/version"])
    func theMinimumAndAboveAreRouted(path: String) {
        #expect(RegexRoutingMiddleware.refusal(forPath: path, maximumVersion: "1.51", minimumVersion: "1.32") == nil)
    }

    @Test func minorVersionsCompareAsNumbers() {
        // 1.9 is older than 1.51, and 1.100 newer: not a string comparison.
        #expect(refusal("/v1.9/version") == nil)
        #expect(refusal("/v1.100/version") != nil)
    }

    @Test func theRefusalReachesTheClientBeforeAnyRoute() async throws {
        try await withApp(configure: { _ in }) { app in
            app.middleware.use(DockerErrorMiddleware(), at: .beginning)
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: VersionRoute())
            try await app.testing().test(.GET, "/v9.99/version") { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("client version 9.99 is too new"))
            }
            try await app.testing().test(.GET, "/v\(getDockerEngineApiMaxVersion())/version") { res async in
                #expect(res.status == .ok)
            }
            try await app.testing().test(.GET, "/version") { res async in
                #expect(res.status == .ok)
            }
        }
    }
}
