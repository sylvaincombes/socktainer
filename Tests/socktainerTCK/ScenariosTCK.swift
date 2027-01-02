import Foundation
import Testing

/// What a real project does: several containers that find each other by name.
@Suite(.enabled(if: TCK.enabled && TCK.dockerCLI != nil), .serialized, .timeLimit(.minutes(10)))
struct ScenariosTCK {
    static let networked = CLITCK.runEndpoints + ["POST /networks/create", "DELETE /networks/{id}"]
    static let hasCompose = TCK.composePlugin || TCK.composeStandalone != nil
    static let hasBuildx: Bool = {
        guard let docker = TCK.dockerCLI else { return false }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: docker)
        probe.arguments = ["buildx", "version"]
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        guard (try? probe.run()) != nil else { return false }
        probe.waitUntilExit()
        return probe.terminationStatus == 0
    }()

    /// On a user-defined network, a container reaches another one by its name and by an alias.
    @Test func containersResolveEachOtherByName() async throws {
        let network = TCK.name()
        let server = TCK.name()
        try await TCK.cli("SCN-001", covers: Self.networked, ["network", "create", "--label", "tck=1", network])
        try await TCK.cli(
            "SCN-002", covers: Self.networked,
            ["run", "-d", "--name", server, "--label", "tck=1", "--network", network, "--network-alias", "tck-alias", TCK.image] + RunOptionsTCK.httpServer)
        let client = ["run", "--rm", "--label", "tck=1", "--network", network, TCK.image, "wget", "-q", "-T", "5", "-O", "-"]
        _ = try await TCK.eventually(seconds: 15) { try await TCK.docker(client + ["http://\(server):8080"]).out == "tck-served" }
        try await TCK.cli("SCN-003", covers: Self.networked, client + ["http://\(server):8080"]) { out, _ in out == "tck-served" }
        try await TCK.cli("SCN-004", covers: Self.networked, client + ["http://tck-alias:8080"]) { out, _ in out == "tck-served" }
        _ = try await TCK.request(.DELETE, "/containers/\(server)", query: ["force": "true"])
        try await TCK.cli("SCN-005", covers: Self.networked, ["network", "rm", network])
    }

    /// The same through Compose: `up`, one service calling the other by its service name, `down`.
    @Test(.enabled(if: ScenariosTCK.hasCompose)) func composeProject() async throws {
        let project = TCK.name()
        let directory = TCK.outDir.appendingPathComponent(project)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = String(decoding: try JSONSerialization.data(withJSONObject: RunOptionsTCK.httpServer, options: [.withoutEscapingSlashes]), as: UTF8.self)
            .replacingOccurrences(of: "$", with: "$$")  // Compose would interpolate a lone $
        let compose = """
            services:
              web:
                image: \(TCK.image)
                labels: { tck: "1" }
                command: \(server)
              client:
                image: \(TCK.image)
                labels: { tck: "1" }
                command: ["sleep", "300"]
                depends_on: [web]
            networks:
              default:
                labels: { tck: "1" }
            """
        try Data(compose.utf8).write(to: directory.appendingPathComponent("compose.yaml"))
        let base = ["compose", "-p", project, "-f", directory.appendingPathComponent("compose.yaml").path]
        let covers = Self.networked + CLITCK.execEndpoints

        try await TCK.cli("SCN-010", covers: covers, base + ["up", "-d"])
        let call = base + ["exec", "-T", "client", "wget", "-q", "-T", "5", "-O", "-", "http://web:8080"]
        _ = try await TCK.eventually(seconds: 15) { try await TCK.docker(call).out == "tck-served" }
        try await TCK.cli("SCN-011", covers: covers, call) { out, _ in out == "tck-served" }
        try await TCK.cli("SCN-012", covers: covers, base + ["ps", "--format", "{{.Service}}"]) { out, _ in
            out.contains("web") && out.contains("client")
        }
        try await TCK.cli("SCN-013", covers: covers, base + ["down", "-v", "-t", "1"])
    }

    /// A project as real ones are written: an image built by Compose, a service that waits for
    /// another one to be healthy, a named volume, a bind mount, an env file, a published port.
    @Test(.enabled(if: ScenariosTCK.hasCompose)) func composeFullProject() async throws {
        let project = TCK.name()
        let directory = TCK.outDir.appendingPathComponent(project)
        let files = FileManager.default
        try files.createDirectory(at: directory.appendingPathComponent("app"), withIntermediateDirectories: true)
        try files.createDirectory(at: directory.appendingPathComponent("conf"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let write = { (name: String, text: String) in try Data(text.utf8).write(to: directory.appendingPathComponent(name)) }
        let server = String(
            decoding: try JSONSerialization.data(withJSONObject: RunOptionsTCK.httpServer, options: [.withoutEscapingSlashes]), as: UTF8.self
        )
        .replacingOccurrences(of: "$", with: "$$")  // Compose would interpolate a lone $
        try write("conf/value", "from-bind\n")
        try write("app.env", "FROM_ENV_FILE=from-env-file\n")
        try write(
            "app/Dockerfile",
            """
            FROM \(TCK.image) AS base
            ARG WHO=nobody
            RUN echo "built-$WHO" > /built.txt
            FROM \(TCK.image)
            COPY --from=base /built.txt /built.txt
            """)
        try write(
            "compose.yaml",
            """
            services:
              db:
                image: \(TCK.image)
                labels: { tck: "1" }
                command: ["sh", "-c", "echo db-started; sleep 2; touch /tmp/ready; sleep 300"]
                healthcheck:
                  test: ["CMD", "test", "-f", "/tmp/ready"]
                  interval: 1s
                  timeout: 2s
                  retries: 30
              app:
                build:
                  context: ./app
                  args: { WHO: tck }
                labels: { tck: "1" }
                command: \(server)
                depends_on:
                  db: { condition: service_healthy }
                env_file: [./app.env]
                volumes:
                  - data:/data
                  - ./conf:/conf:ro
                ports: ["127.0.0.1::8080"]
            volumes:
              data:
                labels: { tck: "1" }
            networks:
              default:
                labels: { tck: "1" }
            """)
        let base = ["compose", "-p", project, "-f", directory.appendingPathComponent("compose.yaml").path]
        let covers = Self.networked + CLITCK.execEndpoints + ["POST /build", "POST /volumes/create", "DELETE /volumes/{name}"]
        let exec = base + ["exec", "-T", "app"]

        do {
            try await TCK.cli("SCN-020", covers: covers, base + ["up", "-d", "--build", "--wait"])
            try await TCK.cli("SCN-021", covers: covers, base + ["ps", "--format", "{{.Service}}:{{.State}}:{{.Health}}"]) { out, _ in
                out.contains("db:running:healthy") && out.contains("app:running")
            }
            try await TCK.cli("SCN-022", covers: covers, exec + ["cat", "/built.txt"]) { out, _ in out == "built-tck\n" }
            try await TCK.cli("SCN-023", covers: covers, exec + ["cat", "/conf/value"]) { out, _ in out == "from-bind\n" }
            try await TCK.cli("SCN-024", covers: covers, exec + ["sh", "-c", "echo $FROM_ENV_FILE"]) { out, _ in out == "from-env-file\n" }
            try await TCK.cli("SCN-025", covers: covers, exec + ["sh", "-c", "echo kept > /data/f"])

            // The port Compose reports is reachable from the host.
            let port = try await TCK.cli("SCN-026", covers: covers, base + ["port", "app", "8080"]) { out, _ in out.hasPrefix("127.0.0.1:") }
            let address = port.out.trimmingCharacters(in: .whitespacesAndNewlines)
            let served = try await TCK.eventually(seconds: 15) {
                try await TCK.run("/usr/bin/curl", ["-s", "--max-time", "2", "http://\(address)"]).out == "tck-served"
            }
            #expect(served, "the published port of the app service answers from the host")

            try await TCK.cli("SCN-027", covers: covers, base + ["logs", "db"]) { out, _ in out.contains("db-started") }
            let copied = directory.appendingPathComponent("built.txt")
            try await TCK.cli("SCN-028", covers: covers + ["GET /containers/{id}/archive"], base + ["cp", "app:/built.txt", copied.path])
            #expect((try? String(contentsOf: copied, encoding: .utf8)) == "built-tck\n")

            // A one-off container of a service whose volume the running service has mounted.
            try await TCK.cli(
                "SCN-029", covers: covers, base + ["run", "--rm", "-T", "--no-deps", "app", "echo", "once"],
                knownIssue: "#671 platform limit: a named volume is attached to one running container at a time"
            ) { out, _ in out.hasSuffix("once\n") }

            try await TCK.cli("SCN-030", covers: covers, base + ["up", "-d", "--no-recreate", "--wait", "--scale", "db=2"])
            try await TCK.cli("SCN-031", covers: covers, base + ["ps", "-q", "db"]) { out, _ in out.split(separator: "\n").count == 2 }

            // The volume outlives the project's containers.
            try await TCK.cli("SCN-032", covers: covers, base + ["down", "-t", "1"])
            try await TCK.cli("SCN-033", covers: covers, base + ["up", "-d", "--wait"])
            try await TCK.cli("SCN-034", covers: covers, exec + ["cat", "/data/f"]) { out, _ in out == "kept\n" }
        } catch {
            _ = try? await TCK.docker(base + ["down", "-v", "-t", "1", "--rmi", "local"])
            throw error
        }
        try await TCK.cli("SCN-035", covers: covers + ["DELETE /images/{name}"], base + ["down", "-v", "-t", "1", "--rmi", "local"])
    }

    /// What Testcontainers does with a container, over the API itself: publish a random port,
    /// wait for a log line and for the health check, find the mapped port, call it, exec, remove.
    @Test func testcontainersFlow() async throws {
        try await TCK.cleaningUp { trash in
            let ready = [
                "sh", "-c",
                "echo tck-ready; touch /tmp/ready; exec " + RunOptionsTCK.httpServer.map { "'\($0.replacingOccurrences(of: "'", with: #"'\''"#))'" }.joined(separator: " "),
            ]
            let created = try await TCK.check(
                "SCN-040", .POST, "/containers/create", query: ["name": TCK.name()],
                json: [
                    "Image": TCK.image, "Cmd": ready, "Labels": TCK.labels, "ExposedPorts": ["8080/tcp": [String: String]()],
                    "Healthcheck": ["Test": ["CMD", "test", "-f", "/tmp/ready"], "Interval": 1_000_000_000, "Retries": 30],
                    "HostConfig": ["PublishAllPorts": true],
                ], expect: 201)
            let id = created["Id"].string ?? "tck-none"
            trash("/containers/\(id)", query: ["force": "true", "v": "true"])
            try await TCK.check("SCN-041", .POST, "/containers/{id}/start", id, expect: 204)

            // Wait strategies: a log line, then the health check.
            let logged = try await TCK.eventually(seconds: 20) {
                try await TCK.request(.GET, "/containers/\(id)/logs", query: ["stdout": "true", "stderr": "true"]).text.contains("tck-ready")
            }
            #expect(logged, "the container's log line arrives")
            let healthy = try await TCK.eventually(seconds: 30) {
                try await TCK.request(.GET, "/containers/\(id)/json")["State"]["Health"]["Status"].string == "healthy"
            }
            #expect(healthy, "the container becomes healthy")

            let inspected = try await TCK.check("SCN-042", .GET, "/containers/{id}/json", id) {
                $0["State"]["Health"]["Status"].string == "healthy" && Int($0["NetworkSettings"]["Ports"]["8080/tcp"].array.first?["HostPort"].string ?? "") != nil
            }
            let port = inspected["NetworkSettings"]["Ports"]["8080/tcp"].array.first?["HostPort"].string ?? "0"
            let served = try await TCK.eventually(seconds: 15) {
                try await TCK.run("/usr/bin/curl", ["-s", "--max-time", "2", "http://127.0.0.1:\(port)"]).out == "tck-served"
            }
            #expect(served, "the randomly published port answers from the host")

            let exec = try await TCK.check(
                "SCN-043", .POST, "/containers/{id}/exec", id, json: ["Cmd": ["cat", "/tmp/ready"], "AttachStdout": true, "AttachStderr": true],
                expect: 201)
            try await TCK.check("SCN-044", .POST, "/exec/{id}/start", exec["Id"].string ?? "tck-none", json: ["Detach": false, "Tty": false])
            try await TCK.check("SCN-045", .GET, "/exec/{id}/json", exec["Id"].string ?? "tck-none") { $0["ExitCode"].int == 0 }
            try await TCK.check("SCN-046", .DELETE, "/containers/{id}", id, query: ["force": "true", "v": "true"], expect: 204)
            try await TCK.check("SCN-047", .GET, "/containers/{id}/json", id, expect: 404)
        }
    }

    /// A container with `--restart always` comes back after its process dies. A socktainer
    /// instance with its own state directory refuses restart policies; nothing is recorded there.
    @Test func restartPolicy() async throws {
        let name = TCK.name()
        let run = ["run", "-d", "--name", name, "--label", "tck=1", "--restart", "always", TCK.image, "sh", "-c", "sleep 300; exit 1"]
        let probe = try await TCK.docker(run)
        _ = try await TCK.request(.DELETE, "/containers/\(name)", query: ["force": "true"])
        guard !probe.err.contains("has its own state directory") else { return }

        try await TCK.cli("SCN-050", covers: CLITCK.runEndpoints, run)
        try await TCK.cli("SCN-051", covers: CLITCK.execEndpoints, ["exec", name, "pkill", "sleep"])
        _ = try await TCK.eventually(seconds: 30) {
            let state = try await TCK.request(.GET, "/containers/\(name)/json")
            // The status, not `Running`: dockerd says a container it is restarting is running.
            return state["RestartCount"].int ?? 0 >= 1 && state["State"]["Status"].string == "running"
        }
        try await TCK.cli("SCN-052", covers: ["GET /containers/{id}/json"], ["inspect", "-f", "{{.State.Status}} {{.RestartCount}}", name]) { out, _ in
            out.hasPrefix("running ") && out != "running 0\n"
        }
        _ = try await TCK.request(.DELETE, "/containers/\(name)", query: ["force": "true"])
    }

    /// `docker buildx build`, which talks to the engine's BuildKit through a session.
    @Test(.enabled(if: ScenariosTCK.hasBuildx)) func buildxBuild() async throws {
        let tag = "\(TCK.name()):v1"
        let directory = TCK.outDir.appendingPathComponent(TCK.name())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dockerfile = """
            FROM \(TCK.image) AS base
            ARG WHO=nobody
            RUN echo "built-$WHO" > /built.txt
            FROM \(TCK.image)
            COPY --from=base /built.txt /built.txt
            """
        try Data(dockerfile.utf8).write(to: directory.appendingPathComponent("Dockerfile"))
        let covers = ["POST /build", "POST /session"]
        try await TCK.cli("SCN-060", covers: covers, ["buildx", "build", "--load", "-t", tag, "--build-arg", "WHO=tck", directory.path])
        try await TCK.cli("SCN-061", covers: CLITCK.runEndpoints, ["run", "--rm", "--label", "tck=1", tag, "cat", "/built.txt"]) { out, _ in
            out == "built-tck\n"
        }
        _ = try await TCK.request(.DELETE, "/images/\(tag)", query: ["force": "true"])
    }
}
