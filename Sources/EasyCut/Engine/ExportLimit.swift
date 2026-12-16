import AVFoundation

struct ExportLimit: Equatable {
    let bytes: Int
    init?(mb: Int) {
        guard (1...100_000).contains(mb) else { return nil }
        bytes = mb * 1_000_000
    }

    func budget(seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int(min(500_000_000, Double(bytes - 16_384) * 7.6 / seconds))
    }

    static func count(_ url: URL) throws -> Int {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
            throw MediaError.failed("내보낸 파일 크기를 확인하지 못했습니다.")
        }
        return size
    }

    // Both preview and final encoding use the bitrate budget for the entire timeline.
    func encode(_ input: URL, to output: URL, format: ExportFormat, rate: Int, audio: Bool) async throws -> Bool {
        guard let ffmpeg = Tools.find("ffmpeg") else { throw MediaError.failed("용량 조절에 FFmpeg가 필요합니다.") }
        let runner = GenerationProcess()
        let audioRate = !audio ? 0 : format == .m4a ? min(192_000, rate) : min(128_000, max(48_000, rate / 6))
        let videoRate = rate - audioRate
        if format == .m4a ? audioRate < 32_000 : videoRate < 80_000 { return false }
        var args = ["-nostdin", "-v", "error", "-xerror", "-i", input.path]
        if format != .m4a {
            let hevc = format == .mp4HEVC
            args += ["-map", "0:v:0", "-c:v", hevc ? "hevc_videotoolbox" : "h264_videotoolbox",
                     "-allow_sw", "1", "-b:v", String(videoRate), "-tag:v", hevc ? "hvc1" : "avc1"]
        }
        if audio { args += ["-map", "0:a:0", "-c:a", "aac", "-b:a", String(audioRate)] }
        args += ["-movflags", "+faststart", output.path]
        _ = try await runner.run(ffmpeg, args, directory: input.deletingLastPathComponent(), timeout: 86400)
        return true
    }

    // Never truncate a movie to meet the byte limit. Retry from the original render.
    func fit(_ input: URL, format: ExportFormat, progress: @escaping (Double) -> Void) async throws -> URL {
        if try Self.count(input) <= bytes { return input }
        let asset = AVURLAsset(url: input)
        let duration = try await asset.load(.duration).seconds
        let audio = try await !asset.loadTracks(withMediaType: .audio).isEmpty
        var rate = budget(seconds: duration)
        for attempt in 0..<3 {
            try Task.checkCancellation()
            let output = input.deletingLastPathComponent().appendingPathComponent("pass-\(attempt).\(format.ext)")
            progress(0.70 + Double(attempt) * 0.1)
            guard try await encode(input, to: output, format: format, rate: rate, audio: audio) else { break }
            let actual = try Self.count(output)
            if actual <= bytes {
                let length = try await AVURLAsset(url: output).load(.duration).seconds
                guard abs(length - duration) < 0.15 else { throw MediaError.failed("압축 후 재생 시간이 달라졌습니다.") }
                return output
            }
            rate = Int(Double(rate) * Double(bytes) / Double(actual) * 0.88)
            try FileManager.default.removeItem(at: output)
        }
        throw MediaError.failed("용량 한도를 맞출 수 없습니다. 더 큰 용량이나 낮은 해상도를 선택해 주세요.")
    }
}
