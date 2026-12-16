import SwiftUI
import UniformTypeIdentifiers

struct InpaintSheet: View {
    @ObservedObject var store: EditorStore
    @Environment(\.dismiss) private var dismiss
    @State private var source: URL?
    @State private var top = 70.0
    @State private var bottom = 100.0
    @State private var job: GenerationProcess?
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("영어 자막 AI 제거").font(.title2.bold())
            Text("원본 영상 전체를 처리해 새 MOV 파일로 가져옵니다. 편집된 타임라인과 원본 파일은 유지됩니다.")
            HStack {
                Text(source?.lastPathComponent ?? "영상을 선택하세요").lineLimit(1)
                Spacer()
                Button("영상 선택…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.movie]
                    if panel.runModal() == .OK { source = panel.url; message = "" }
                }
            }.disabled(job != nil)
            Group {
                Text("화면 위에서부터 탐색할 범위  \(Int(top))% – \(Int(bottom))%")
                Slider(value: $top, in: 0...(bottom - 3), step: 1) { Text("시작") }
                Slider(value: $bottom, in: (top + 3)...100, step: 1) { Text("끝") }
            }.disabled(job != nil)
            Text("범위 안의 다른 영문도 지워질 수 있어요. 자막에 가깝게 좁혀 주세요. 움직이는 배경은 깜빡이거나 흐려질 수 있습니다.")
                .foregroundStyle(.secondary)
            if !message.isEmpty { Text(message).foregroundStyle(.red).lineLimit(5) }
            HStack {
                if let job {
                    ProgressView().controlSize(.small)
                    Text("이 Mac에서 배경 복원 중…")
                    Spacer()
                    Button("중단") { job.cancel() }
                } else {
                    Spacer()
                    Button("닫기") { dismiss() }
                    Button("복원 시작") { start() }.disabled(source == nil).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24).frame(width: 480).interactiveDismissDisabled(job != nil)
        .onAppear {
            if let clip = store.selectedClips.first, let asset = store.project.asset(clip.assetID),
               asset.kind == .video { source = asset.url }
        }
        .onDisappear { job?.cancel() }
    }

    private func start() {
        let dir = AppPaths.support.appendingPathComponent("Inpaint")
        let python = dir.appendingPathComponent("venv/bin/python")
        let model = dir.appendingPathComponent("lama.onnx")
        guard let source, let script = Bundle.main.path(forResource: "inpaint", ofType: "py"),
              FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.fileExists(atPath: model.path) else {
            message = "이 Mac에 EasyCut용 LaMa 모델과 실행 환경이 필요합니다."
            return
        }
        let name = String(source.deletingPathExtension().lastPathComponent.prefix(40))
        let output = dir.appendingPathComponent("\(name)-복원-\(UUID().uuidString).mov")
        let runner = GenerationProcess()
        job = runner
        message = ""
        Task { @MainActor in
            defer { job = nil }
            do {
                _ = try await runner.run(python.path, ["-I", script, source.path, output.path,
                    model.path, String(Int(top)), String(Int(bottom))], directory: dir, timeout: 86400)
                store.importFiles([output])
                dismiss()
            } catch {
                try? FileManager.default.removeItem(at: output)
                message = error is CancellationError ? "복원을 중단했습니다." :
                    String(error.localizedDescription.split(separator: "\n").last ?? "복원 실패")
            }
        }
    }
}
