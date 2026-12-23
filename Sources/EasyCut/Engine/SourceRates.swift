import AVFoundation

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
