import CryptoKit
import Darwin
import Foundation

/// The signed installer carries both npm trees and an arm64 Chromium shell.
/// Extract them once into writable storage for webpack and Chromium.
struct BundledVideoTools {
    let node: String
    let root: URL
    var browser: String { root.appendingPathComponent("chrome-headless-shell-mac-arm64/chrome-headless-shell").path }
    var remotionModules: URL { root.appendingPathComponent("VideoRuntime/node_modules") }
    var hyperFramesModules: URL { root.appendingPathComponent("HyperFrames/node_modules") }

    private var ready: Bool {
        FileManager.default.isExecutableFile(atPath: browser)
            && VideoGenerationJob.managedRuntimeReady(modules: remotionModules)
            && HyperFramesRuntime.isReady(modules: hyperFramesModules)
    }

    static func load(process: GenerationProcess) async throws -> Self? {
        guard let resources = Bundle.main.resourceURL,
              Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        let source = resources.appendingPathComponent("VideoTools")
        let node = resources.appendingPathComponent("bin/node").path
        let manifest = try Data(contentsOf: source.appendingPathComponent("SHA256SUMS"))
        let key = SHA256.hash(data: manifest).map { String(format: "%02x", $0) }.joined()
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: node) else { throw MediaError.failed("EasyCut의 내장 Node 실행 파일을 찾을 수 없습니다.") }
        let cache = AppPaths.support.appendingPathComponent("video-tools", isDirectory: true)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        let tools = Self(node: node, root: cache.appendingPathComponent(key, isDirectory: true))
        if tools.ready { return tools }

        let fd = open(cache.appendingPathComponent(key + ".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        if tools.ready { return tools }
        let staging = cache.appendingPathComponent(".install-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        _ = try await process.run("/usr/bin/shasum", ["-a", "256", "-c", "SHA256SUMS"], directory: source)
        for archive in ["renderers.tgz", "browser.zip"] {
            _ = try await process.run("/usr/bin/tar", ["-xf", source.appendingPathComponent(archive).path, "-C", staging.path],
                                      directory: staging)
        }
        guard Self(node: node, root: staging).ready else { throw MediaError.failed("EasyCut에 포함된 영상 도구의 압축을 풀지 못했습니다.") }
        try Task.checkCancellation()
        if fm.fileExists(atPath: tools.root.path) {
            guard renamex_np(staging.path, tools.root.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            try fm.moveItem(at: staging, to: tools.root)
        }
        return tools
    }
}
