import AVFoundation
import Combine

/// Gather track metadata during import and project loading, never in the export sheet.
struct SourceRates {
    let path: String
    var video = 0.0
    var fps = 0.0
    var hevc = false
    var audio = 0.0
    var channels = 0
    @MainActor private static var cache: [UUID: SourceRates] = [:]

    @MainActor static func lookup(_ source: MediaAsset) -> SourceRates? {
        guard let rates = cache[source.id], rates.path == source.path else { return nil }
        return rates
    }

    static func preload(_ source: MediaAsset) async {
        guard source.kind != .image, await lookup(source) == nil else { return }
        let asset = AVURLAsset(url: source.url)
        let video = try? await asset.loadTracks(withMediaType: .video).first
        let audio = try? await asset.loadTracks(withMediaType: .audio).first
        await record(source, video: video, audio: audio)
    }

    static func record(_ source: MediaAsset, video: AVAssetTrack?, audio: AVAssetTrack?) async {
        var info = SourceRates(path: source.path)
        if let video {
            if let rate = try? await video.load(.estimatedDataRate), rate.isFinite { info.video = Double(rate) }
            if let fps = try? await video.load(.nominalFrameRate), fps.isFinite { info.fps = Double(fps) }
            if let desc = try? await video.load(.formatDescriptions).first {
                info.hevc = CMFormatDescriptionGetMediaSubType(desc) == kCMVideoCodecType_HEVC
            }
        }
        if let audio {
            if let rate = try? await audio.load(.estimatedDataRate), rate.isFinite { info.audio = Double(rate) }
            if let desc = try? await audio.load(.formatDescriptions).first,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) {
                info.channels = Int(asbd.pointee.mChannelsPerFrame)
            }
        }
        await store(info, id: source.id)
    }

    @MainActor private static func store(_ info: SourceRates, id: UUID) {
        if cache.count >= 2048, let key = cache.keys.first { cache.removeValue(forKey: key) }
        cache[id] = info
    }

    var audioEstimate: Double {
        guard audio > 0 else { return 160_000 }
        return channels == 1 ? min(128_000, audio * 0.72) : min(256_000, audio * 1.3)
    }
}

struct ExportEstimate: Equatable {
    let project: Project
    let format: ExportFormat
    let size: CGSize
    let captions: Bool

    var limit: ExportLimit? = nil

    // Same-session measurements are estimates until this render finishes.
    var historyKey: Int {
        var hash = Hasher()
        hash.combine(project)
        hash.combine(format.rawValue)
        hash.combine(size.width)
        hash.combine(size.height)
        hash.combine(captions)
        hash.combine(limit?.bytes)
        return hash.finalize()
    }

    @MainActor var quickBytes: Double {
        let duration = project.duration
        guard duration.isFinite, duration > 0 else { return 0 }
        let assets = Dictionary(project.assets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let pixels = size.width * size.height * project.fps
        let hevc = format == .mp4HEVC
        let floorRate = max(12_000, pixels * (hevc ? 0.0011 : 0.00055))
        let defaultRate = pixels * (hevc ? 0.135 : 0.18)
        var videoBits = 0.0, videoSeconds = 0.0
        var audioBits = 0.0, audioSeconds = 0.0
        for track in project.tracks {
            for clip in track.clips {
                guard let id = clip.assetID, let asset = assets[id] else { continue }
                let seconds = min(duration, clip.duration)
                let rates = SourceRates.lookup(asset)
                if !track.muted, clip.volume > 0.001, asset.hasAudio || asset.kind == .audio {
                    audioBits += seconds * (rates?.audioEstimate ?? 160_000)
                    audioSeconds += seconds
                }
                guard !track.hidden, asset.kind == .video else { continue }
                var rate = defaultRate
                if let rates, rates.video > 0, asset.width * asset.height > 0 {
                    // Normalize source bitrate for resolution, cadence and codec efficiency.
                    let frames = rates.fps > 0 ? rates.fps : project.fps
                    let density = rates.video * (rates.hevc ? 1.4 : 1) / (asset.width * asset.height * frames)
                    let cadence = min(1, frames * clip.speed / max(1, project.fps))
                    // Smooth saturation avoids treating moderate and high motion identically.
                    let complexity = 0.235 * (1 - exp(-12 * density))
                    let efficiency = hevc ? min(1, 0.90 + complexity * 0.7) : 1
                    rate = max(floorRate, pixels * complexity * efficiency * sqrt(max(0, cadence)))
                }
                videoBits += rate * seconds
                videoSeconds += seconds
            }
        }
        // Overlaid clips share one output frame and simultaneous sounds are mixed.
        var video = max(floorRate, videoBits / max(duration, videoSeconds))
        var audio = audioBits / max(duration, audioSeconds)
        switch format {
        case .movProRes:
            video = pixels * 2.36
            audio = audioSeconds > 0 ? 1_536_000 : 0
        case .m4a:
            video = 0
            if audioSeconds == 0 { audio = 128_000 }
        default:
            if captions && !project.captions.isEmpty { video += min(60_000, pixels * 0.001) }
        }
        let overhead = (format == .m4a ? 900.0 : 2400.0) + duration * (format == .m4a ? 190 : 640)
        let raw = (video + audio) * duration / 8 + overhead
        guard let limit, format != .movProRes, raw > Double(limit.bytes) else { return raw }
        let budget = Double(limit.budget(seconds: duration))
        let sound = format == .m4a ? min(192_000, budget) :
            (audioSeconds > 0 ? min(128_000, max(48_000, budget / 6)) : 0)
        let constrained = sound + min(video, max(0, budget - sound))
        return min(Double(limit.bytes), constrained * duration / 8 + overhead)
    }

    static func display(_ bytes: Double) -> String {
        guard bytes > 0 && bytes.isFinite else { return "—" }
        if bytes >= 1e9 { return String(format: "%.2f GB", bytes / 1e9) }
        if bytes >= 1e6 { return String(format: "%.2f MB", bytes / 1e6) }
        return String(format: "%.0f KB", max(1, bytes / 1000))
    }
}

/// The measured file is the deliverable. Keep it only while the export sheet needs it.
final class MeasuredExport {
    let request: ExportEstimate
    private let directory: URL
    private let file: URL
    private(set) var bytes = 0

    init(_ request: ExportEstimate) {
        self.request = request
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("easycut-measure-\(UUID().uuidString)")
        file = directory.appendingPathComponent("output.\(request.format.ext)")
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func prepare(cancel: Exporter.Box, progress: @escaping (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try await Exporter.export(project: request.project, format: request.format, size: request.size,
                                  burnCaptions: request.captions, to: file, cancel: cancel,
                                  limit: request.limit, progress: progress)
        try Task.checkCancellation()
        bytes = try ExportLimit.count(file)
    }

    func save(to url: URL) async throws {
        let fm = FileManager.default
        let staged = url.deletingLastPathComponent().appendingPathComponent(".easycut-save-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staged) }
        try Task.checkCancellation()
        try fm.copyItem(at: file, to: staged)
        try Task.checkCancellation()
        guard try ExportLimit.count(staged) == bytes else { throw MediaError.failed("파일 복사 검증 실패") }
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: staged)
        } else {
            try fm.moveItem(at: staged, to: url)
        }
    }
}

/// One render per settings change, shared by the size readout and the Save action.
@MainActor
final class AutomaticExport: ObservableObject {
    @Published private(set) var bytes: Int?
    @Published private(set) var progress = 0.0
    @Published private(set) var failure: String?
    private(set) var request: ExportEstimate?
    private var job: Task<MeasuredExport, Error>?
    private var generation = UUID()
    private static var history: [Int: Double] = [:]
    private var initialBytes: Double?

    private func prediction(_ input: ExportEstimate) -> Double {
        Self.history[input.historyKey] ?? input.quickBytes
    }

    func readout(for input: ExportEstimate) -> (bytes: Double, exact: Bool) {
        if request == input, let bytes { return (Double(bytes), true) }
        if request == input, let initialBytes { return (initialBytes, false) }
        return (prediction(input), false)
    }

    func reset() {
        generation = UUID()
        job?.cancel()
        job = nil
        request = nil
        initialBytes = nil
        bytes = nil
        failure = nil
        progress = 0
    }

    func schedule(_ input: ExportEstimate?) {
        guard request != input || failure != nil else { return }
        reset()
        guard let input, input.project.duration > 0 else { return }
        request = input
        initialBytes = prediction(input)
        let token = generation
        job = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 550_000_000)
                let output = MeasuredExport(input)
                try await output.prepare(cancel: Exporter.Box()) { value in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, value > self.progress else { return }
                        self.progress = value
                    }
                }
                try Task.checkCancellation()
                guard self?.generation == token else { throw CancellationError() }
                if Self.history.count >= 64, let oldest = Self.history.keys.first {
                    Self.history.removeValue(forKey: oldest)
                }
                Self.history[input.historyKey] = Double(output.bytes)
                self?.bytes = output.bytes
                return output
            } catch {
                if self?.generation == token && !Task.isCancelled {
                    self?.failure = error.localizedDescription
                }
                throw error
            }
        }
    }

    func result(for input: ExportEstimate) async throws -> MeasuredExport {
        schedule(input)
        guard let job else { throw MediaError.failed("타임라인이 비어 있습니다.") }
        let token = generation
        let output = try await job.value
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
        return output
    }
}
