import Foundation

/// A generated scene describes layers. EasyCut owns every HTML tag and timeline instruction.
struct HyperFramesScene: Decodable {
    enum Kind: String, Decodable { case text, rect, ellipse }

    struct Layer: Decodable {
        let kind: Kind
        let color: String
        let x, y, width, height: Double
        let toX, toY, start, end, fontSize: Double?
        let text: String?
    }

    let background: String
    let layers: [Layer]

    static let prompt = """
    HyperFrames renders a silent HTML/GSAP motion graphic. For "source" supply a STRING containing ONLY JSON matching this example:
    {"background":"#152540","layers":[{"kind":"ellipse","color":"#eebb55","x":5,"y":30,"width":18,"height":18,"toX":65,"toY":30,"start":0,"end":1},{"kind":"text","color":"#ffffff","text":"Example","fontSize":8,"x":10,"y":64,"width":80,"height":22}]}
    Choose a background and 1–64 layers in back-to-front order. kind is text, rect or ellipse. All colors use six-digit #RRGGBB. x,y are top-left coordinates as percentages of the canvas (-100 to 200); width,height are percentages (greater than 0, up to 200). Optional toX,toY are the destination coordinates and default to x,y. Motion is smooth between start and end. start/end are fractions of total duration with 0 <= start < end <= 1, default 0/1; the layer is visible during that interval. Text is centered within the box; fontSize is a percentage of the shorter canvas side (1–35, default 7). Preserve the brief's language and time events by choosing intervals. Use only these fields. Do not write HTML, JavaScript, CSS, asset paths or commands.
    """

    static func decode(_ source: String) throws -> Self {
        let invalid = MediaError.failed("HyperFrames 장면의 레이어·색상·위치·시간 형식을 확인해 다시 생성하세요.")
        guard let scene = try? JSONDecoder().decode(Self.self, from: Data(source.utf8)),
              (1...64).contains(scene.layers.count), colorIsValid(scene.background) else { throw invalid }
        for layer in scene.layers {
            let start = layer.start ?? 0, end = layer.end ?? 1
            guard colorIsValid(layer.color), start >= 0, end <= 1, start < end,
                  [layer.x, layer.y, layer.toX ?? layer.x, layer.toY ?? layer.y].allSatisfy({ (-100...200).contains($0) }),
                  layer.width > 0, layer.width <= 200, layer.height > 0, layer.height <= 200,
                  (1...35).contains(layer.fontSize ?? 7) else { throw invalid }
            if layer.kind == .text {
                guard let text = layer.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      text.count <= 1200 else { throw invalid }
            }
        }
        return scene
    }

    private static func colorIsValid(_ value: String) -> Bool {
        value.range(of: #"\A#[0-9a-fA-F]{6}\z"#, options: .regularExpression) != nil
    }

    func write(request: VideoGenerationRequest, directory: URL) throws {
        let project = directory.appendingPathComponent("motion", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let gsap = directory.appendingPathComponent("node_modules/gsap/dist/gsap.min.js")
        try Data(contentsOf: gsap).write(to: project.appendingPathComponent("gsap.min.js"), options: .atomic)
        var elements: [String] = [], timeline: [String] = []
        for (index, layer) in layers.enumerated() {
            let start = (layer.start ?? 0) * request.duration
            let end = (layer.end ?? 1) * request.duration
            let style: String
            let content: String
            if layer.kind == .text {
                let size = (layer.fontSize ?? 7) / 100 * Double(min(request.width, request.height))
                style = "color:\(layer.color);font-size:\(size)px"
                content = (layer.text ?? "").replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            } else {
                let radius = layer.kind == .ellipse ? "50%" : "0"
                style = "background:\(layer.color);border-radius:\(radius)"
                content = ""
            }
            let frame = "left:\(layer.x)%;top:\(layer.y)%;width:\(layer.width)%;height:\(layer.height)%"
            elements.append(#"<div id="layer\#(index)" class="layer" style="\#(frame);\#(style)">\#(content)</div>"#)
            let dx = ((layer.toX ?? layer.x) - layer.x) / 100 * Double(request.width)
            let dy = ((layer.toY ?? layer.y) - layer.y) / 100 * Double(request.height)
            let target = "'#layer\(index)'"
            timeline.append("tl.set(\(target), {visibility:'visible'}, \(start));")
            timeline.append("tl.to(\(target), {x:\(dx),y:\(dy),duration:\(end-start),ease:'power1.inOut'}, \(start));")
            if end < request.duration { timeline.append("tl.set(\(target), {visibility:'hidden'}, \(end));") }
        }
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><title>EasyCut</title>
        <style>*{box-sizing:border-box}html,body{margin:0}#stage{position:relative;overflow:hidden;width:\(request.width)px;height:\(request.height)px;background:\(background)}
        .layer{position:absolute;visibility:hidden;display:flex;align-items:center;justify-content:center;white-space:pre-wrap;overflow-wrap:anywhere;overflow:hidden;text-align:center;font:700 16px/1.12 -apple-system,'Apple SD Gothic Neo',sans-serif}</style>
        </head><body><main id="stage" data-composition-id="easycut" data-start="0" data-duration="\(request.duration)" data-width="\(request.width)" data-height="\(request.height)" data-fps="\(request.fps)">
        \(elements.joined(separator: "\n"))
        </main><script src="gsap.min.js"></script><script>
        const tl = gsap.timeline({paused:true});
        \(timeline.joined(separator: "\n"))
        tl.to({}, {duration:\(request.duration)}, 0);
        window.__timelines = {easycut:tl};
        </script></body></html>
        """
        try html.write(to: project.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
    }
}

extension VideoGenerationJob {
    func runHyperFrames(_ arguments: [String], process: GenerationProcess, timeout: TimeInterval) async throws -> String {
        var environment = AgentLink.environment
        environment["HYPERFRAMES_BROWSER_PATH"] = browser
        environment["HYPERFRAMES_FFMPEG_PATH"] = ffmpeg
        environment["HYPERFRAMES_FFPROBE_PATH"] = Tools.find("ffprobe") ?? Self.executable("ffprobe")
        let mediaTools = URL(fileURLWithPath: ffmpeg).deletingLastPathComponent().path
        let nodeTools = URL(fileURLWithPath: node).deletingLastPathComponent().path
        environment["PATH"] = [nodeTools, mediaTools, environment["PATH"] ?? ""].joined(separator: ":")
        environment["HYPERFRAMES_NO_TELEMETRY"] = "1"
        environment["HYPERFRAMES_NO_UPDATE_CHECK"] = "1"
        return try await process.run(node, ["node_modules/" + HyperFramesRuntime.cli] + arguments,
                                     directory: directory, environment: environment, timeout: timeout)
    }

    func renderHyperFrames(to output: URL, process: GenerationProcess) async throws {
        let options = ["render", "motion", "--fps", String(request.fps), "--workers", "1"]
        let encoders = try await process.run(ffmpeg, ["-hide_banner", "-encoders"], directory: directory, timeout: 15)
        if encoders.contains("libx264") {
            _ = try await runHyperFrames(options + ["--output", output.path], process: process, timeout: 1800)
            return
        }
        // EasyCut's LGPL FFmpeg ships VideoToolbox but omits the lavfi input used
        // by the HyperFrames hardware probe. Capture its actual frames, then encode locally.
        guard encoders.contains("h264_videotoolbox") else { throw MediaError.failed("FFmpeg에 H.264 인코더가 없습니다.") }
        let frames = directory.appendingPathComponent("motion-frames-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: frames) }
        _ = try await runHyperFrames(options + ["--format", "png-sequence", "--output", frames.path],
                                     process: process, timeout: 1800)
        _ = try await process.run(ffmpeg, [
            "-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-framerate", String(request.fps),
            "-start_number", "1", "-i", frames.appendingPathComponent("frame_%06d.png").path,
            "-c:v", "h264_videotoolbox", "-allow_sw", "1", "-q:v", "65",
            "-vf", "scale=out_color_matrix=bt709:out_range=tv", "-pix_fmt", "yuv420p",
            "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv",
            "-movflags", "+faststart", output.path
        ], directory: directory, timeout: 600)
    }

    func hyperFramesPreviews(process: GenerationProcess) async throws {
        let snapshots = directory.appendingPathComponent("motion-previews", isDirectory: true)
        let times = [0.1, 0.35, 0.6, 0.85].map { fraction in
            String(Double(Int(Double(request.frames) * fraction)) / Double(request.fps))
        }.joined(separator: ",")
        _ = try await runHyperFrames(["snapshot", "motion", "--at", times, "--no-end", "--output", snapshots.path],
                                     process: process, timeout: 240)
        let frames = try FileManager.default.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("frame-") && $0.pathExtension == "png" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard frames.count == previews.count else { throw MediaError.failed("HyperFrames 샘플 이미지 4장을 만들지 못했습니다.") }
        for (frame, output) in zip(frames, previews) {
            try Data(contentsOf: frame).write(to: output, options: .atomic)
        }
    }
}
