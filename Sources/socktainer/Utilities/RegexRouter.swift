import Foundation
import Vapor

extension RoutesBuilder {
    var app: Application {
        self as! Application
    }

    func registerVersionedRoute<T: AsyncResponseEncodable & Sendable>(
        _ method: HTTPMethod,
        pattern: String,
        use closure: @escaping @Sendable (Request) async throws -> T
    ) throws {
        try app.regexRouter.register(method, pattern: pattern, use: closure)
    }
}

struct RegexRoute {
    let method: HTTPMethod
    let regex: NSRegularExpression
    let handler: @Sendable (Request, [String]) async throws -> Response
}

final class RegexRouter: @unchecked Sendable {
    fileprivate var routes: [RegexRoute] = []
    private var middlewareInstalled = false
    private let logger: Logger

    init(logger: Logger) {
        self.logger = logger
    }

    func register(
        _ method: HTTPMethod, pattern: String,
        handler: @escaping @Sendable (Request, [String]) async throws -> Response
    ) throws {
        let regex = try NSRegularExpression(pattern: pattern)
        routes.append(RegexRoute(method: method, regex: regex, handler: handler))
    }

    func register<T: AsyncResponseEncodable & Sendable>(
        _ method: HTTPMethod, pattern: String,
        use closure: @escaping @Sendable (Request) async throws -> T
    ) throws {
        // Convert Moby/Docker API pattern like "/images/{name:.*}/json" to regex
        let (regexPattern, parameterNames) = convertMobyRoutePatternToRegex(pattern)
        let regex = try NSRegularExpression(pattern: regexPattern)

        // Log registration details using instance logger
        logger.debug("RegexRouter: Registering \(method.rawValue) route - Pattern: '\(pattern)' -> Regex: '\(regexPattern)' with parameters: \(parameterNames)")

        let handler: @Sendable (Request, [String]) async throws -> Response = { req, groups in
            req.logger.debug("RegexRouter: Setting parameters from groups: \(groups) with names: \(parameterNames)")

            // Set parameters based on captured groups and their names
            for (index, paramName) in parameterNames.enumerated() {
                if index < groups.count {
                    let value = groups[index]
                    // Only set parameter if the captured value is not empty
                    if !value.isEmpty {
                        req.parameters.set(paramName, to: value)
                        req.logger.debug("RegexRouter: Set parameter '\(paramName)' = '\(value)'")

                        // Log version parameter specifically for debugging
                        if paramName == "version" {
                            req.logger.debug("RegexRouter: API version found in URL: v\(value)")
                        }
                    }
                }
            }
            let result = try await closure(req)
            return try await result.encodeResponse(for: req)
        }

        routes.append(RegexRoute(method: method, regex: regex, handler: handler))
    }

    private func convertMobyRoutePatternToRegex(_ pattern: String) -> (regex: String, parameterNames: [String]) {
        var regexPattern = pattern
        var parameterNames: [String] = []

        // Add version parameter as first capture group (optional)
        parameterNames.append("version")

        // Find all parameters like {paramName:.*} or {paramName}
        let parameterRegex = try! NSRegularExpression(pattern: #"\{([^:}]+)(?::[^}]*)?\}"#)
        let matches = parameterRegex.matches(in: pattern, range: NSRange(location: 0, length: pattern.count))

        // Extract parameter names in order (after version)
        for match in matches {
            let paramNameRange = match.range(at: 1)
            let paramName = (pattern as NSString).substring(with: paramNameRange)
            parameterNames.append(paramName)
        }

        // Replace all parameter patterns with capture groups
        regexPattern = parameterRegex.stringByReplacingMatches(
            in: regexPattern,
            range: NSRange(location: 0, length: regexPattern.count),
            withTemplate: "(.+)"
        )

        // Add optional version prefix: /v1.47/images/... or /images/...
        // Group 1: version (e.g., "1.47")
        // Group 2+: original parameters
        regexPattern = "^(?:/v([0-9]+\\.[0-9]+))?" + regexPattern + "$"

        return (regexPattern, parameterNames)
    }

    func installMiddleware(on app: Application) {
        guard !middlewareInstalled else { return }
        app.middleware.use(RegexRoutingMiddleware(regexRouter: self))
        middlewareInstalled = true
    }
}

struct RegexRoutingMiddleware: Middleware {
    let regexRouter: RegexRouter

    /// The 400, with moby's wording, for a path prefixed with an API version above
    /// `maximumVersion` (`/v9.99/…`) or below `minimumVersion`; nil for a version this daemon
    /// serves, and for a path with no version prefix.
    static func refusal(forPath path: String, maximumVersion: String, minimumVersion: String? = nil) -> Abort? {
        guard path.hasPrefix("/v"), let end = path.dropFirst(2).firstIndex(of: "/") ?? Optional(path.endIndex) else { return nil }
        let requested = String(path[path.index(path.startIndex, offsetBy: 2)..<end])
        guard let wanted = versionNumbers(requested), let maximum = versionNumbers(maximumVersion) else { return nil }
        if wanted.major > maximum.major || (wanted.major == maximum.major && wanted.minor > maximum.minor) {
            return Abort(.badRequest, reason: "client version \(requested) is too new. Maximum supported API version is \(maximumVersion)")
        }
        if let minimumVersion, let minimum = versionNumbers(minimumVersion),
            wanted.major < minimum.major || (wanted.major == minimum.major && wanted.minor < minimum.minor)
        {
            return Abort(
                .badRequest, reason: "client version \(requested) is too old. Minimum supported API version is \(minimumVersion), please upgrade your client to a newer version")
        }
        return nil
    }

    private static func versionNumbers(_ version: String) -> (major: Int, minor: Int)? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let major = Int(parts[0]), let minor = Int(parts[1]), major >= 0, minor >= 0 else { return nil }
        return (major, minor)
    }

    func respond(to request: Request, chainingTo next: Responder) -> EventLoopFuture<Response> {
        let path = request.url.path

        // Before any routing, as moby's version middleware: a client pinned to an API newer
        // or older than the ones served is told so, rather than served replies in a shape it
        // does not expect.
        if let refusal = Self.refusal(
            forPath: path, maximumVersion: getDockerEngineApiMaxVersion(), minimumVersion: getDockerEngineApiMinVersion())
        {
            return request.eventLoop.makeFailedFuture(refusal)
        }

        request.logger.debug("RegexRouter: Checking path '\(path)' against \(regexRouter.routes.count) registered routes")

        for route in regexRouter.routes where route.method == request.method {
            let range = NSRange(location: 0, length: path.utf16.count)
            request.logger.debug("RegexRouter: Testing regex pattern '\(route.regex.pattern)' against path '\(path)'")

            if let match = route.regex.firstMatch(in: path, range: range) {
                let groups = (1..<match.numberOfRanges).compactMap { groupIndex in
                    let range = match.range(at: groupIndex)
                    // Check if the range is valid (NSNotFound indicates no match for optional groups)
                    guard range.location != NSNotFound else { return "" }
                    return (path as NSString).substring(with: range)
                }

                request.logger.debug("RegexRouter: MATCHED! Captured groups: \(groups)")

                let promise = request.eventLoop.makePromise(of: Response.self)
                promise.completeWithTask {
                    try await route.handler(request, groups)
                }
                return promise.futureResult
            }
        }

        request.logger.debug("RegexRouter: No regex routes matched, passing to next middleware")
        return next.respond(to: request)
    }
}

private struct RegexRouterKey: StorageKey {
    typealias Value = RegexRouter
}

extension Application {
    var regexRouter: RegexRouter {
        guard let stored = self.storage[RegexRouterKey.self] else {
            fatalError("RegexRouter must be configured with a logger. Call app.setRegexRouter() in configure.swift")
        }
        return stored
    }

    func setRegexRouter(_ router: RegexRouter) {
        self.storage[RegexRouterKey.self] = router
    }

    func regexRouter(with logger: Logger) -> RegexRouter {
        RegexRouter(logger: logger)
    }
}
