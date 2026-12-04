import Darwin
import Foundation

enum HyperFramesRuntime {
    private static let folderName = "hyperframes-runtime-v1"
    static let cli = "hyperframes/bin/hyperframes.mjs"

    private static var resources: URL {
        if let url = Bundle.main.url(forResource: "HyperFrames", withExtension: nil) { return url }
        // The SwiftPM development executable runs outside the installed app bundle.
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/HyperFrames")
    }

    static func isReady(modules: URL) -> Bool {
        let root = modules.deletingLastPathComponent()
        guard let expected = try? Data(contentsOf: resources.appendingPathComponent("package-lock.json")),
              let installed = try? Data(contentsOf: root.appendingPathComponent("package-lock.json")),
              expected == installed else { return false }
        return [cli, "hyperframes/dist/cli.js", "gsap/dist/gsap.min.js"].allSatisfy {
            FileManager.default.isReadableFile(atPath: modules.appendingPathComponent($0).path)
        }
    }

    static func prepare(process: GenerationProcess, node: String, npm: String) async throws -> URL {
        let fm = FileManager.default
        let support = AppPaths.support
        let runtime = support.appendingPathComponent(folderName, isDirectory: true)
        let modules = runtime.appendingPathComponent("node_modules", isDirectory: true)
        let version = try await process.run(node, ["-p", "process.versions.node"], directory: support)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard version.compare("22.19.0", options: .numeric) != .orderedAscending else {
            throw MediaError.failed("HyperFrames를 사용하려면 Node.js 22.19 이상이 필요합니다. 현재 버전은 \(version)입니다.")
        }
        if isReady(modules: modules) { return modules }

        // Serialize repairs across EasyCut instances. The OS releases this lock on exit.
        let fd = open(support.appendingPathComponent(".hyperframes-install.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        if isReady(modules: modules) { return modules }
        let staging = support.appendingPathComponent(".hyperframes-install-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        for file in ["package.json", "package-lock.json"] {
            try fm.copyItem(at: resources.appendingPathComponent(file), to: staging.appendingPathComponent(file))
        }
        var env = AgentLink.environment
        let nodeBin = URL(fileURLWithPath: node).deletingLastPathComponent().path
        env["PATH"] = nodeBin + ":" + (env["PATH"] ?? "")
        env["HYPERFRAMES_NO_TELEMETRY"] = "1"
        env["HYPERFRAMES_NO_UPDATE_CHECK"] = "1"
        _ = try await process.run(npm, ["ci", "--ignore-scripts", "--no-audit", "--no-fund", "--cache",
                                        support.appendingPathComponent("hyperframes-npm-cache").path],
                                  directory: staging, environment: env, timeout: 600)
        let stagedModules = staging.appendingPathComponent("node_modules")
        guard isReady(modules: stagedModules) else { throw MediaError.failed("HyperFrames 설치 파일을 확인하지 못했습니다. 다시 시도해 주세요.") }
        _ = try await process.run(node, [stagedModules.appendingPathComponent(cli).path, "--version"],
                                  directory: staging, environment: env, timeout: 30)
        try Task.checkCancellation()
        if fm.fileExists(atPath: runtime.path) {
            // Atomically swap the prepared directory with the previous installation.
            guard renamex_np(staging.path, runtime.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            try fm.moveItem(at: staging, to: runtime)
        }
        return modules
    }
}
