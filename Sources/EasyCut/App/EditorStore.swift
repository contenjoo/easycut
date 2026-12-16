import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

enum LeftTab: String, CaseIterable, Identifiable {
    case media = "미디어"
    case transcript = "대본"
    case captions = "자막"
    case ai = "AI"
    var id: String { rawValue }
    var symbol: String {
        switch self { case .media: "square.stack"; case .transcript: "text.alignleft"; case .captions: "captions.bubble"; case .ai: "sparkles" }
    }
}

struct JobProgress: Equatable {
    var value: Double
    var message: String
}

/// 앱 전체 편집 상태
@MainActor
final class EditorStore: ObservableObject {
    @Published private(set) var project = Project()
    @Published var selection: Set<UUID> = []
    @Published var selectedCaption: UUID?
    @Published var markIn: Double?
    @Published var markOut: Double?
    @Published var projectURL: URL? {
        didSet {
            guard projectURL != oldValue else { return }
            projectFileDate = projectURL.flatMap(RecoveryFiles.modificationDate)
            externalChangePending = false
        }
    }
    /// 열거나 저장할 때 본 프로젝트 파일의 수정 시각. 디스크의 시각이 달라지면 다른 곳에서 저장한 것으로 본다.
    private(set) var projectFileDate: Date?
    /// 다른 곳에서 파일이 바뀌어 자동 저장을 멈춘 상태 (사용자가 고를 때까지)
    @Published private(set) var externalChangePending = false
    @Published var dirty = false
    @Published var toast: String?
    @Published var alert: String?
    @Published var transcribing: [UUID: JobProgress] = [:]
    /// MKV 등 변환 중인 파일 (파일 이름 → 진행률)
    @Published var converting: [String: JobProgress] = [:]
    @Published var leftTab: LeftTab = .media
    @Published var zoom: Double = 40 // px / 초
    /// 타임라인 트랙 한 줄 높이 (px)
    @Published var trackHeight: Double = {
        let v = UserDefaults.standard.double(forKey: "trackHeight")
        return v > 0 ? v : 58
    }() { didSet { UserDefaults.standard.set(trackHeight, forKey: "trackHeight") } }
    static let trackHeightRange: ClosedRange<Double> = 40...160
    func changeTrackHeight(by f: Double) {
        trackHeight = min(Self.trackHeightRange.upperBound, max(Self.trackHeightRange.lowerBound, (trackHeight * f).rounded()))
    }
    @Published var showExport = false
    @Published var showShortcuts = false
    @Published var showSTTSettings = false
    @Published var showSilenceSheet = false
    @Published var showInpaint = false
    @Published var showLinkSheet = false
    @Published var showClaudeSheet = false
    @Published var showNaturalEdit = false
    @Published var showVideoGeneration = false
    @AppStorage("spokenEditEnabled") var spokenEditEnabled = false
    @Published var naturalEditBackup: Project?
    func restoreNaturalEdit() {
        guard let backup = naturalEditBackup, !ai.busy else { return }
        apply { $0 = backup }; naturalEditBackup = nil
    }
    @Published var showRecordSheet = false
    @Published var snapping = true
    @Published var followPlayhead = true
    @Published var timelineVersion = 0
    /// 무음 컷 미리보기 (타임라인에 빨간색으로 표시)
    @Published var silencePreview: [ClosedRange<Double>] = []
    @Published var showAIPanel = false
    /// 개인정보 찾는 중인 클립 (클립 id → 진행률)
    @Published var privacyScanning: [UUID: JobProgress] = [:]
    /// 미리보기에서 고른 가리기 영역
    @Published var selectedBlur: UUID?
    /// 미리보기에서 끌어서 가리기 영역 그리기
    @Published var drawingBlur = false
    private(set) var loudness: [UUID: [Float]] = [:]

    @AppStorage("sttEngine") var sttEngineRaw: String = STTEngine.apple.rawValue
    @AppStorage("sttLanguage") var sttLanguageID: String = "ko-KR"
    @AppStorage("whisperModel") var whisperModelID: String = WhisperModel.all[0].id
    /// 자막을 지우면 그 구간 영상도 함께 잘라낸다
    @AppStorage("captionCutsVideo") var captionCutsVideo = true {
        willSet { objectWillChange.send() }
    }
    /// 바뀔 때마다 프로젝트 파일에 자동 저장 (저장한 적 없는 프로젝트의 복구용 파일은 이 설정과 상관없이 항상 보관)
    @AppStorage("autosave") var autosaveEnabled = true

    let player = PlayerController()
    let media = MediaCache()
    let downloader = ModelDownloader()
    lazy var ai = AIAssistant(store: self)
    lazy var videoGenerator = VideoGenerator()
    lazy var control = ControlServer(store: self)
    lazy var recording = RecordController(store: self)

    // 가져오기를 시작한 프로젝트가 바뀌면 뒤늦게 도착한 파일을 새 프로젝트에 넣지 않는다.
    private var editingSession = UUID()
    private var undoStack: [Project] = []
    private var redoStack: [Project] = []
    private var lastCoalesceKey: String?
    private var lastCoalesceTime = Date.distantPast
    private var rebuildTask: Task<Void, Never>?
    private var transcribeTasks: [UUID: Task<Void, Never>] = [:]
    private var clipboard: [(track: Int, clip: Clip)] = []
    private var toastTask: Task<Void, Never>?
    private var privacyTasks: [UUID: Task<Void, Never>] = [:]

    var sttEngine: STTEngine {
        get { STTEngine(rawValue: sttEngineRaw) ?? .apple }
        set { sttEngineRaw = newValue.rawValue; objectWillChange.send() }
    }

    var sttLanguage: STTLanguage {
        STTLanguage.all.first { $0.id == sttLanguageID } ?? STTLanguage.all[0]
    }

    var whisperModel: WhisperModel {
        WhisperModel.all.first { $0.id == whisperModelID } ?? WhisperModel.all[0]
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var time: Double { player.time }

    init() {
        Task { _ = try? await BlankVideo.url() }
        if UserDefaults.standard.object(forKey: "whisperModel") == nil,
           let installed = WhisperModel.all.first(where: \.isInstalled) {
            whisperModelID = installed.id
        }
        // Whisper가 준비돼 있고 사용자가 엔진을 고른 적 없으면 더 빠르고 정확한 Whisper를 기본으로
        if UserDefaults.standard.object(forKey: "sttEngine") == nil && Transcriber.whisperReady {
            sttEngineRaw = STTEngine.whisper.rawValue
        }
    }

    /// 인식 중간 결과를 실행 취소 기록 없이 바로 반영
    private func setWordsLive(_ id: UUID, _ words: [Word]) {
        guard let i = project.assets.firstIndex(where: { $0.id == id }) else { return }
        project.assets[i].words = words
        timelineVersion += 1
    }

    /// 실행 취소로 되돌릴 때 그 뒤에 생긴 대본은 지우지 않는다
    private func keepTranscripts(_ p: Project) -> Project {
        var p = p
        for i in p.assets.indices where p.assets[i].words == nil {
            if let cur = project.asset(p.assets[i].id)?.words { p.assets[i].words = cur }
        }
        return p
    }

    // MARK: 변경 적용

    /// 프로젝트를 바꾸고 실행 취소 기록을 남긴다. coalesce 키가 같으면 연속 조작을 하나로 묶는다.
    func apply(_ coalesce: String? = nil, _ change: (inout Project) -> Void) {
        var p = project
        change(&p)
        p.normalize()
        guard p != project else { return }
        let now = Date()
        let merge = coalesce != nil && coalesce == lastCoalesceKey && now.timeIntervalSince(lastCoalesceTime) < 1.5
        if !merge {
            undoStack.append(project)
            if undoStack.count > 300 { undoStack.removeFirst() }
        }
        lastCoalesceKey = coalesce
        lastCoalesceTime = now
        redoStack.removeAll()
        setProject(p)
    }

    private func setProject(_ p: Project) {
        project = p
        dirty = true
        scheduleAutosave()
        let ids = Set(p.tracks.flatMap(\.clips).map(\.id))
        selection = selection.intersection(ids)
        if let c = selectedCaption, !p.captions.contains(where: { $0.id == c }) { selectedCaption = nil }
        timelineVersion += 1
        scheduleRebuild()
    }

    func undo() {
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(project)
        lastCoalesceKey = nil
        setProject(keepTranscripts(prev))
        showToast("실행 취소")
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(project)
        lastCoalesceKey = nil
        setProject(keepTranscripts(next))
        showToast("다시 실행")
    }

    func scheduleRebuild(immediate: Bool = false) {
        rebuildTask?.cancel()
        let p = project
        rebuildTask = Task { [weak self] in
            if !immediate { try? await Task.sleep(nanoseconds: 120_000_000) }
            guard !Task.isCancelled, let self else { return }
            do {
                let built = try await CompositionBuilder.build(project: p, renderSize: CompositionBuilder.previewSize(for: p))
                guard !Task.isCancelled else { return }
                if built.duration <= 0 { self.player.clear() } else { self.player.load(built) }
                if !built.missing.isEmpty {
                    self.showToast("찾을 수 없는 파일: \(Set(built.missing).joined(separator: ", "))")
                }
            } catch {
                self.alert = "미리보기 생성 실패: \(error.localizedDescription)"
            }
        }
    }

    func showToast(_ s: String) {
        toast = L(s)
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    // MARK: 가져오기

    func importPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = MediaProbe.importTypes
        panel.message = "영상, 오디오, 사진 파일을 선택하세요"
        guard panel.runModal() == .OK else { return }
        importFiles(panel.urls)
    }

    /// 파일을 미디어 목록에 추가. place가 있으면 타임라인에도 놓는다.
    func importFiles(_ urls: [URL], place: (track: Int, time: Double)? = nil, subtitles: [Caption] = []) {
        Task { [editingSession] in
            guard editingSession == self.editingSession else { return }
            await importFilesNow(urls, place: place, subtitles: subtitles)
        }
    }

    /// 영상 링크(유튜브 등)에서 받아 가져오기. 성공하면 받은 파일 경로
    @discardableResult
    func importLink(_ link: String, options: LinkImporter.Options) async -> URL? {
        let session = editingSession
        let key = "링크 영상"
        converting[key] = JobProgress(value: 0, message: "준비 중…")
        leftTab = .media
        defer { converting[key] = nil }
        do {
            let r = try await LinkImporter.download(link, options: options) { v, m in
                Task { @MainActor [weak self] in if self?.converting[key] != nil { self?.converting[key] = JobProgress(value: v, message: m) } }
            }
            guard session == editingSession else { return nil }
            let file = r.file
            // VP9·AV1 등 편집에 맞지 않는 코덱이면 MKV처럼 변환해서 가져온다 (이름은 원래 제목 유지)
            let force: Set<URL> = MediaConverter.needsTranscode(file) ? [file] : []
            await importFilesNow([file], place: nil, subtitles: r.subtitles, convert: force)
            return session == editingSession ? r.file : nil
        } catch {
            if session == editingSession && !(error is CancellationError) { alert = error.localizedDescription }
            return nil
        }
    }

    private func importFilesNow(_ urls: [URL], place: (track: Int, time: Double)?, subtitles: [Caption], convert: Set<URL> = []) async {
        do {
            let session = editingSession
            var added: [MediaAsset] = []
            var failed: [String] = []
            var embeddedSubs: [Caption] = subtitles
            for url in urls {
                guard session == editingSession else { return }
                if let existing = project.assets.first(where: { $0.path == url.path || $0.originalPath == url.path }) { added.append(existing); continue }
                do {
                    if MediaConverter.needsConversion(url) || convert.contains(url) {
                        let name = url.lastPathComponent
                        converting[name] = JobProgress(value: 0, message: "준비 중…")
                        defer { converting[name] = nil }
                        let r = try await MediaConverter.convert(url) { v, m in
                            Task { @MainActor [weak self] in if self?.converting[name] != nil { self?.converting[name] = JobProgress(value: v, message: m) } }
                        }
                        var a = try await MediaProbe.probe(r.video)
                        a.name = name
                        a.originalPath = url.path
                        added.append(a)
                        if embeddedSubs.isEmpty { embeddedSubs = r.subtitles }
                    } else {
                        added.append(try await MediaProbe.probe(url))
                    }
                } catch { failed.append(error.localizedDescription) }
            }
            guard session == editingSession else { return }
            if !failed.isEmpty { alert = failed.joined(separator: "\n") }
            guard !added.isEmpty else { return }
            let wasEmpty = project.duration == 0
            apply { p in
                for a in added where !p.assets.contains(where: { $0.id == a.id }) { p.assets.append(a) }
                // 첫 영상이면 캔버스를 영상 크기에 맞춘다
                if wasEmpty, p.assets.filter({ $0.kind == .video }).count == added.filter({ $0.kind == .video }).count,
                   let v = added.first(where: { $0.kind == .video }), v.width > 0 {
                    p.canvasWidth = v.width
                    p.canvasHeight = v.height
                }
                if let place {
                    var t = place.time
                    for a in added {
                        let id = p.insert(asset: a, track: place.track, at: t)
                        t = p.clip(id)?.end ?? t
                    }
                } else if wasEmpty {
                    // 빈 프로젝트면 바로 타임라인에 순서대로 놓는다
                    for a in added { Self.autoPlace(a, in: &p, at: nil) }
                }
            }
            // 빈 프로젝트에 자막 트랙이 든 MKV를 가져오면 자막도 함께
            if wasEmpty && place == nil && project.captions.isEmpty && !embeddedSubs.isEmpty {
                apply { $0.captions = embeddedSubs; $0.showCaptions = true }
            }
            for a in added { media.prepare(a) }
            showToast("\(added.count)개 파일을 가져왔습니다" + (embeddedSubs.isEmpty ? "" : " (자막 \(embeddedSubs.count)개)"))
        }
    }

    /// 종류에 맞는 트랙에 자동 배치 (영상→트랙1 끝, 오디오→트랙3, 사진→트랙2 재생헤드)
    static func autoPlace(_ a: MediaAsset, in p: inout Project, at time: Double?) {
        switch a.kind {
        case .video: p.insert(asset: a, track: 0, at: time ?? p.trackEnd(0))
        case .image: p.insert(asset: a, track: min(1, p.tracks.count), at: time ?? p.trackEnd(1))
        case .audio:
            let ti = max(2, p.tracks.count - 1)
            p.insert(asset: a, track: ti, at: time ?? p.trackEnd(ti))
        }
    }

    func addToTimeline(_ assetID: UUID, track: Int? = nil, at time: Double? = nil) {
        guard let a = project.asset(assetID) else { return }
        guard !a.isMissing else { alert = "\(a.name) 파일을 찾을 수 없습니다."; return }
        apply { p in
            if let track { p.insert(asset: a, track: track, at: time ?? p.trackEnd(track)) } else { Self.autoPlace(a, in: &p, at: time) }
        }
    }

    func removeAsset(_ id: UUID) {
        apply { p in
            p.assets.removeAll { $0.id == id }
            for ti in p.tracks.indices { p.tracks[ti].clips.removeAll { $0.assetID == id } }
        }
    }

    // MARK: 프로젝트 파일

    // 프로젝트를 바꿀 때 이전 구간·클립을 대상으로 한 명령이 새 프로젝트에 적용되지 않도록 한다.
    private func resetEditingState() {
        editingSession = UUID()
        autosaveTask?.cancel()
        rebuildTask?.cancel()
        undoStack.removeAll()
        redoStack.removeAll()
        lastCoalesceKey = nil
        naturalEditBackup = nil
        clipboard.removeAll()
        silencePreview = []
        beginMarking()
        clearMarks()
        drawingBlur = false
        player.clear()
    }

    func newProject() {
        guard confirmDiscard() else { return }
        resetEditingState()
        project = Project()
        projectURL = nil
        dirty = false
        timelineVersion += 1
        clearRecovery()
    }

    /// 셀프테스트에서 저장 확인창의 응답을 지정한다.
    var discardResponder: (() -> NSApplication.ModalResponse)?

    private func askAboutDiscard() -> NSApplication.ModalResponse {
        if let discardResponder { return discardResponder() }
        let a = NSAlert()
        a.messageText = "저장하지 않은 변경 사항이 있습니다."
        a.informativeText = "저장하지 않고 계속할까요?"
        a.addButton(withTitle: "저장")
        a.addButton(withTitle: "저장 안 함")
        a.addButton(withTitle: "취소")
        return a.localized().runModal()
    }

    func confirmDiscard() -> Bool {
        guard dirty else { return true }
        switch askAboutDiscard() {
        case .alertFirstButtonReturn: return save()
        case .alertSecondButtonReturn: clearRecovery(); return true
        default: return false
        }
    }

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "easycut") ?? .json, .json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    @discardableResult
    func open(_ url: URL, discardingChanges: Bool = false) -> Bool {
        do {
            // 열 수 없는 파일을 고르거나 열기를 취소한 경우 기존 복구 파일을 유지한다.
            func readProject() throws -> (Project, Date?) {
                let date = RecoveryFiles.modificationDate(url)
                return (try JSONDecoder().decode(Project.self, from: Data(contentsOf: url)), date)
            }
            var (p, date) = try readProject()
            if !discardingChanges && dirty {
                guard confirmDiscard() else { return false }
                // 확인창에서 같은 경로로 저장했을 수 있다.
                if projectURL == url || date != RecoveryFiles.modificationDate(url) {
                    (p, date) = try readProject()
                }
            }
            resetEditingState()
            project = p
            projectURL = url
            projectFileDate = date
            externalChangePending = false
            dirty = false
            timelineVersion += 1
            clearRecovery()
            for a in p.assets { media.prepare(a) }
            scheduleRebuild(immediate: true)
            restoreConvertedAssets()
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
            return true
        } catch {
            alert = "프로젝트를 열 수 없습니다: \(error.localizedDescription)"
            return false
        }
    }

    /// 변환 캐시가 지워졌으면 원본(MKV 등)에서 다시 변환
    func restoreConvertedAssets() {
        let targets = project.assets.filter { $0.isMissing && $0.originalPath.map { FileManager.default.fileExists(atPath: $0) } == true }
        guard !targets.isEmpty else { return }
        Task { [editingSession] in
            for a in targets {
                guard editingSession == self.editingSession else { return }
                guard let orig = a.originalPath else { continue }
                converting[a.name] = JobProgress(value: 0, message: "다시 변환 중…")
                if let r = try? await MediaConverter.convert(URL(fileURLWithPath: orig), progress: { _, _ in }),
                   editingSession == self.editingSession {
                    apply { p in if let i = p.assets.firstIndex(where: { $0.id == a.id }) { p.assets[i].path = r.video.path } }
                    if let fixed = project.asset(a.id) { media.prepare(fixed) }
                }
                converting[a.name] = nil
            }
        }
    }

    @discardableResult
    func save(as: Bool = false) -> Bool {
        var url = projectURL
        if url == nil || `as` {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [UTType(filenameExtension: "easycut") ?? .json]
            panel.nameFieldStringValue = L("새 프로젝트.easycut")
            guard panel.runModal() == .OK, let u = panel.url else { return false }
            url = u
        } else if let u = url, projectFileChangedOnDisk(u) {
            // 다른 창·다른 Mac에서 저장한 내용을 말없이 덮어쓰지 않는다
            switch askAboutExternalChange(u) {
            case .overwrite: keepExternalVersion(u)
            case .saveAs: return save(as: true)
            case .reopen: open(u, discardingChanges: true); return false
            case .cancel: externalChangePending = true; return false
            }
        }
        guard let url else { return false }
        do {
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys]
            try enc.encode(project).write(to: url, options: .atomic)
            projectURL = url
            projectFileDate = RecoveryFiles.modificationDate(url)
            externalChangePending = false
            dirty = false
            autosaveTask?.cancel()
            clearRecovery()
            showToast("저장했습니다")
            return true
        } catch {
            alert = "저장 실패: \(error.localizedDescription)"
            return false
        }
    }

    // MARK: 타임라인 편집

    var selectedClips: [Clip] { selection.compactMap { project.clip($0) } }

    func splitAtPlayhead(all: Bool = false) {
        let t = time
        if all || selection.isEmpty {
            apply { $0.splitAll(at: t) }
        } else {
            let ids = selection
            var newIDs: [UUID] = []
            apply { p in
                for id in ids { if let n = p.split(clip: id, at: t) { newIDs.append(n) } }
            }
            if !newIDs.isEmpty { selectClips(Set(newIDs)) }
        }
        showToast("분할")
    }

    func cutMarkedRange() {
        guard let r = markRange else { return }
        apply { $0.rippleDelete(from: r.lowerBound, to: r.upperBound) }
        clearMarks()
        showToast("구간 삭제")
    }

    func deleteSelection(ripple: Bool) {
        if markRange != nil, selection.isEmpty {
            cutMarkedRange()
            return
        }
        if selection.isEmpty, let cid = selectedCaption {
            deleteCaptions([cid])
            return
        }
        guard !selection.isEmpty else { return }
        let ids = selection
        apply { $0.delete(clips: ids, ripple: ripple) }
        selection = []
        showToast(ripple ? "리플 삭제" : "삭제")
    }

    func duplicateSelection() {
        let clips = selection.compactMap { id -> (Int, Clip)? in
            guard let loc = project.locate(clip: id) else { return nil }
            return (loc.track, project.tracks[loc.track].clips[loc.index])
        }
        guard !clips.isEmpty else { return }
        var newIDs: Set<UUID> = []
        // 여러 개(그룹)를 복제하면 배치를 유지한 채 통째로 바로 뒤에 놓는다
        let offset = (clips.map(\.1.end).max() ?? 0) - (clips.map(\.1.start).min() ?? 0)
        var groupMap: [UUID: UUID] = [:]
        apply { p in
            for (ti, c) in clips {
                var n = c
                n.id = UUID()
                n.start = c.start + offset
                n.groupID = c.groupID.map { g in groupMap[g] ?? { let x = UUID(); groupMap[g] = x; return x }() }
                p.tracks[ti].clips.append(n)
                p.resolveOverlaps(track: ti, pinned: n.id)
                newIDs.insert(n.id)
            }
        }
        selectClips(newIDs)
    }

    func copySelection() {
        clipboard = selection.compactMap { id in
            guard let loc = project.locate(clip: id) else { return nil }
            return (loc.track, project.tracks[loc.track].clips[loc.index])
        }
        if !clipboard.isEmpty { showToast("\(clipboard.count)개 클립 복사") }
    }

    func cutSelection() {
        guard !selection.isEmpty else { return }
        copySelection()
        deleteSelection(ripple: false)
    }

    func paste() {
        guard let base = clipboard.map(\.clip.start).min() else { return }
        let t = time
        var newIDs: Set<UUID> = []
        let items = clipboard
        var groupMap: [UUID: UUID] = [:]
        apply { p in
            for (ti, c) in items {
                var n = c
                n.id = UUID()
                n.groupID = c.groupID.map { g in groupMap[g] ?? { let x = UUID(); groupMap[g] = x; return x }() }
                n.start = t + (c.start - base)
                while p.tracks.count <= ti { p.tracks.append(Track(name: "트랙 \(p.tracks.count + 1)")) }
                p.tracks[ti].clips.append(n)
                p.resolveOverlaps(track: ti, pinned: n.id)
                newIDs.insert(n.id)
            }
        }
        selectClips(newIDs)
    }

    // MARK: 그룹 · 합치기

    func groupSelection() {
        guard selection.count >= 2 else { showToast("묶을 클립을 2개 이상 선택하세요 (빈 곳을 끌거나 ⇧/⌘+클릭)"); return }
        var ok = false
        let ids = selection
        apply { ok = $0.group(ids) }
        selection = project.groupMembers(of: ids)
        if ok { showToast("\(selection.count)개 클립을 그룹으로 묶었습니다 (⇧⌘G 해제)") }
    }

    func ungroupSelection() {
        guard project.tracks.flatMap(\.clips).contains(where: { selection.contains($0.id) && $0.groupID != nil }) else {
            showToast("그룹으로 묶인 클립을 선택하세요"); return
        }
        let ids = selection
        apply { $0.ungroup(ids) }
        showToast("그룹을 풀었습니다")
    }

    func joinSelection() {
        guard selection.count >= 2 else { showToast("합칠 클립을 2개 이상 선택하세요"); return }
        let ids = selection
        var r = (merged: 0, grouped: 0)
        apply { r = $0.join(ids) }
        let alive = Set(project.tracks.flatMap(\.clips).map(\.id))
        selection = project.groupMembers(of: ids.intersection(alive))
        var parts: [String] = []
        if r.merged > 0 { parts.append("잘린 조각 \(r.merged)곳을 하나로 합침") }
        if r.grouped > 0 { parts.append("나머지 \(r.grouped)개는 빈틈 없이 붙여 그룹으로 묶음") }
        showToast(parts.isEmpty ? "합칠 수 있는 클립이 없습니다 (같은 트랙에서 이웃한 클립을 선택하세요)" : parts.joined(separator: ", "))
    }

    private func selectClips(_ ids: Set<UUID>) {
        selectedCaption = nil
        selectedBlur = nil
        if markRange != nil { clearMarks() }
        selection = ids
    }

    func selectAll() {
        selectClips(Set(project.tracks.flatMap(\.clips).map(\.id)))
    }

    func setSpeed(_ s: Double, for ids: Set<UUID>? = nil) {
        let targets = ids ?? selection
        guard !targets.isEmpty else {
            showToast("속도를 바꿀 클립을 선택하세요")
            return
        }
        apply("speed-\(targets.hashValue)") { p in
            p.setSpeeds(clips: targets, s)
        }
    }

    func updateClip(_ id: UUID, key: String, _ f: (inout Clip) -> Void) {
        apply("\(key)-\(id)") { p in
            guard let loc = p.locate(clip: id) else { return }
            f(&p.tracks[loc.track].clips[loc.index])
        }
    }

    // MARK: 목소리 선명하게 · 음량

    /// 클립 소음 줄이기를 켜고 끈다. 켤 때 소음 줄인 소리 파일을 미리 만들어 바로 들어 볼 수 있게 한다.
    func setDenoise(_ on: Bool, for ids: [UUID]) {
        apply("denoise") { p in
            for id in ids { if let loc = p.locate(clip: id) { p.tracks[loc.track].clips[loc.index].denoise = on ? true : nil } }
        }
        guard on else { return }
        let assets = AudioPolish.pendingDenoise(project)
        guard !assets.isEmpty else { return }
        showToast(L("목소리를 선명하게 다듬는 중…"))
        Task {
            var failed: String?
            for a in assets {
                do { try await AudioPolish.ensureDenoised(a) } catch { failed = error.localizedDescription }
            }
            if let failed { alert = failed } else { showToast(L("소음 줄이기 준비 완료")) }
            scheduleRebuild(immediate: true)
        }
    }

    func setLoudness(_ target: Double?) {
        apply("loudness") { $0.loudnessTarget = target }
    }

    func setAutoDuck(_ on: Bool) {
        apply("auto-duck") { $0.autoDuck = on ? true : nil }
    }

    // MARK: 가리기 (개인정보)

    static let manualBlurLabel = "직접 지정"

    /// 선택 클립 화면을 읽어 개인정보가 보이는 자리를 찾아 가린다. 다시 찾으면 전에 자동으로 찾은 영역은 바뀐다.
    func scanPrivacy(_ clipID: UUID, options: PrivacyScanner.Options, style: BlurStyle = .blur) {
        guard privacyTasks[clipID] == nil, let clip = project.clip(clipID), let asset = project.asset(clip.assetID) else { return }
        guard asset.kind != .audio else { alert = "화면이 있는 영상이나 사진을 골라 주세요."; return }
        guard !asset.isMissing else { alert = "\(asset.name) 파일을 찾을 수 없습니다."; return }
        player.pause()
        privacyScanning[clipID] = JobProgress(value: 0, message: "화면 읽는 중…")
        let from = asset.kind == .image ? 0 : clip.sourceIn, to = asset.kind == .image ? 0 : clip.sourceOut
        // 실제 찾기는 따로 돌리고, 중지하면 그 작업까지 멈춘다
        let worker = Task.detached(priority: .userInitiated) {
            try await PrivacyScanner.scan(asset: asset, from: from, to: to, options: options) { v in
                Task { @MainActor [weak self] in
                    guard let self, self.privacyTasks[clipID] != nil else { return }
                    self.privacyScanning[clipID]?.value = v
                }
            }
        }
        privacyTasks[clipID] = Task { [weak self] in
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard let self, !Task.isCancelled else { return }
            self.privacyScanning[clipID] = nil
            self.privacyTasks[clipID] = nil
            switch result {
            case .failure(let error):
                if !(error is CancellationError) { self.alert = error.localizedDescription }
            case .success(var found):
                for i in found.indices { found[i].style = style }
                self.apply { p in
                    guard let loc = p.locate(clip: clipID) else { return }
                    let keep = (p.tracks[loc.track].clips[loc.index].blurs ?? []).filter { !$0.isAutoFound }
                    let all = keep + found
                    p.tracks[loc.track].clips[loc.index].blurs = all.isEmpty ? nil : all
                }
                if found.isEmpty {
                    self.showToast("가릴 개인정보를 찾지 못했습니다")
                } else {
                    let kinds = Dictionary(grouping: found, by: \.label).map { "\(L($0.key)) \($0.value.count)" }.sorted().joined(separator: ", ")
                    self.showToast("\(found.count)곳을 가렸습니다 (\(kinds))")
                }
            }
        }
    }

    /// 패널에서 중지할 수 있는 찾기인지 (AI가 돌리는 찾기는 AI 쪽에서 끝난다)
    func canCancelPrivacyScan(_ clipID: UUID) -> Bool { privacyTasks[clipID] != nil }

    func cancelPrivacyScan(_ clipID: UUID) {
        privacyTasks[clipID]?.cancel()
        privacyTasks[clipID] = nil
        privacyScanning[clipID] = nil
    }

    /// 재생헤드부터 클립 끝까지 보이는 가리기 영역 추가 (rect: 원본 화면 비율, 왼쪽 위 원점)
    @discardableResult
    func addBlur(_ clipID: UUID, rect: CGRect? = nil, style: BlurStyle = .blur) -> UUID? {
        guard let clip = project.clip(clipID), let asset = project.asset(clip.assetID), asset.kind != .audio else { return nil }
        let r = rect ?? CGRect(x: 0.35, y: 0.4, width: 0.3, height: 0.2)
        let image = asset.kind == .image
        let s = clip.sourceTime(atTimeline: min(max(time, clip.start), clip.end))
        let region = BlurRegion(x: r.minX, y: r.minY, w: r.width, h: r.height,
                                start: image ? 0 : (s >= clip.sourceOut - 0.05 ? clip.sourceIn : s),
                                end: image ? 1e6 : clip.sourceOut, style: style, label: Self.manualBlurLabel)
        apply { p in
            guard let loc = p.locate(clip: clipID) else { return }
            p.tracks[loc.track].clips[loc.index].blurs = (p.tracks[loc.track].clips[loc.index].blurs ?? []) + [region]
        }
        selectedBlur = region.id
        return region.id
    }

    func updateBlur(_ clipID: UUID, _ blurID: UUID, key: String = "blur", _ f: (inout BlurRegion) -> Void) {
        updateClip(clipID, key: "\(key)-\(blurID)") { c in
            guard let i = c.blurs?.firstIndex(where: { $0.id == blurID }) else { return }
            f(&c.blurs![i])
            var r = c.blurs![i]
            r.w = min(1, max(0.005, r.w)); r.h = min(1, max(0.005, r.h))
            r.x = min(1 - r.w, max(0, r.x)); r.y = min(1 - r.h, max(0, r.y))
            if r.end < r.start + 0.05 { r.end = r.start + 0.05 }
            c.blurs![i] = r
        }
    }

    /// ids가 nil이면 클립의 가리기를 모두 지운다
    func removeBlurs(_ clipID: UUID, _ ids: Set<UUID>? = nil) {
        // 지울 때마다 따로 되돌릴 수 있게 묶지 않는다
        updateClip(clipID, key: "blurdel-\(UUID())") { c in
            if let ids { c.blurs?.removeAll { ids.contains($0.id) } } else { c.blurs = nil }
            if c.blurs?.isEmpty == true { c.blurs = nil }
        }
        if let b = selectedBlur, ids == nil || ids!.contains(b) { selectedBlur = nil }
    }

    func addTextClip() {
        let t = time
        var id: UUID?
        apply { p in
            let ti = max(1, p.tracks.count - 1)
            id = p.insertText("텍스트를 입력하세요", track: ti, at: t)
        }
        if let id { selectClips([id]) }
    }

    func addTrack() {
        apply { p in p.tracks.append(Track(name: "트랙 \(p.tracks.count + 1)")) }
    }

    func removeEmptyTracks() {
        apply { p in
            p.tracks.removeAll { $0.clips.isEmpty }
            if p.tracks.isEmpty { p.tracks = [Track(name: "트랙 1")] }
            for i in p.tracks.indices { p.tracks[i].name = "트랙 \(i + 1)" }
        }
    }

    func toggleTrack(_ ti: Int, mute: Bool) {
        apply { p in
            guard p.tracks.indices.contains(ti) else { return }
            if mute { p.tracks[ti].muted.toggle() } else { p.tracks[ti].hidden.toggle() }
        }
    }

    // MARK: 구간 (In/Out)

    var markRange: ClosedRange<Double>? {
        guard let a = markIn, let b = markOut, abs(b - a) > 0.02 else { return nil }
        return min(a, b)...max(a, b)
    }

    func beginMarking() {
        selection = []
        selectedCaption = nil
        selectedBlur = nil
    }

    func setMarkIn() { beginMarking(); markIn = time; if let o = markOut, o < time { markOut = nil }; showToast("시작 지점 (I) \(TimeFormat.clock(time))") }
    func setMarkOut() { beginMarking(); markOut = time; if let i = markIn, i > time { markIn = nil }; showToast("끝 지점 (O) \(TimeFormat.clock(time))") }
    func clearMarks() { markIn = nil; markOut = nil }

    // MARK: 재생 이동

    func seek(_ t: Double) { player.seek(t) }

    /// 변경한 효과가 합성된 뒤 선택 항목의 시작(또는 끝 전환 직전)부터 다시 재생한다.
    func previewSelectedEffect(fromEnd: Bool = false, captionsOnly: Bool = false) {
        let originalSelection = selection
        let originalCaption = selectedCaption
        let start: Double
        if captionsOnly {
            let caption = project.captions.first(where: { $0.id == selectedCaption })
                ?? project.captions.first(where: { $0.start <= time && $0.end > time })
                ?? project.captions.first
            guard let caption else { showToast("자막을 먼저 추가하세요"); return }
            start = caption.start
        } else if selection.count == 1, let id = selection.first, let clip = project.clip(id) {
            let window = clip.transitionOut?.clampedDuration(for: clip.duration) ?? min(0.6, clip.duration / 2)
            start = fromEnd ? max(clip.start, clip.end - window - 0.25) : clip.start
        } else if let id = selectedCaption, let caption = project.captions.first(where: { $0.id == id }) {
            start = caption.start
        } else {
            start = project.captions.first(where: { $0.start <= time && $0.end > time })?.start ?? 0
        }
        player.pause()
        let version = timelineVersion
        let pending = rebuildTask
        Task { [weak self] in
            await pending?.value
            guard let self, self.timelineVersion == version,
                  self.selection == originalSelection, self.selectedCaption == originalCaption else { return }
            self.seek(start)
            self.player.play()
        }
    }

    func jumpEditPoint(forward: Bool) {
        let pts = project.editPoints + project.captions.flatMap { [$0.start] }
        let t = time
        if forward {
            if let n = pts.filter({ $0 > t + 0.01 }).min() { seek(n) }
        } else {
            if let n = pts.filter({ $0 < t - 0.01 }).max() { seek(n) } else { seek(0) }
        }
    }

    // MARK: 음성 인식 / 대본

    /// 타임라인에 쓰인 미디어 중 아직 인식하지 않은 것 전부 인식
    func transcribeTimeline() {
        let used = Set(project.tracks.flatMap(\.clips).compactMap(\.assetID))
        let targets = project.assets.filter { used.contains($0.id) && $0.hasAudio && $0.words == nil }
        if targets.isEmpty {
            let any = project.assets.filter { used.contains($0.id) && $0.hasAudio }
            if any.isEmpty { alert = "음성이 있는 영상/오디오를 먼저 타임라인에 올려 주세요." } else {
                let a = NSAlert()
                a.messageText = "이미 인식이 끝났습니다. 다시 인식할까요?"
                a.informativeText = "기존 대본 수정 내용은 사라집니다."
                a.addButton(withTitle: "다시 인식"); a.addButton(withTitle: "취소")
                if a.localized().runModal() == .alertFirstButtonReturn { any.forEach { transcribe($0.id) } }
            }
            return
        }
        targets.forEach { transcribe($0.id) }
    }

    /// Whisper 모델을 받고(필요하면) 기본 엔진으로 설정. 받은 뒤 이어서 할 일을 실행
    func prepareWhisper(then next: (() -> Void)? = nil) {
        guard Transcriber.whisperBinary != nil else {
            alert = "Whisper 엔진을 찾을 수 없습니다. 최신 EasyCut을 다시 설치해 주세요."
            return
        }
        if Transcriber.whisperReady {
            sttEngine = .whisper
            next?()
            return
        }
        let model = WhisperModel.all[0]
        leftTab = .transcript
        Task {
            await downloader.download(model)
            if model.isInstalled {
                whisperModelID = model.id
                sttEngine = .whisper
                showToast("Whisper 준비 완료")
                next?()
            } else if let e = downloader.error {
                alert = e
            }
        }
    }

    func transcribe(_ assetID: UUID) {
        guard let asset = project.asset(assetID), transcribeTasks[assetID] == nil else { return }
        // Whisper를 골랐는데 모델이 없으면 먼저 받고 이어서 인식
        if sttEngine == .whisper && !Transcriber.whisperReady {
            if downloader.downloading == nil { prepareWhisper { [weak self] in self?.transcribe(assetID) } }
            return
        }
        guard asset.hasAudio else { alert = "\(asset.name)에는 오디오가 없습니다."; return }
        let engine = sttEngine, lang = sttLanguage, model = whisperModel
        transcribing[assetID] = JobProgress(value: 0, message: "준비 중…")
        leftTab = .transcript
        transcribeTasks[assetID] = Task { [weak self] in
            do {
                let words = try await Transcriber.transcribe(url: asset.url, engine: engine, language: lang, whisperModel: model, partial: { ws in
                    Task { @MainActor in
                        guard let self, self.transcribing[assetID] != nil else { return }
                        self.setWordsLive(assetID, ws)
                    }
                }) { v, m in
                    Task { @MainActor in self?.transcribing[assetID] = JobProgress(value: v, message: m) }
                }
                guard let self else { return }
                self.transcribing[assetID] = nil
                self.transcribeTasks[assetID] = nil
                self.apply { p in
                    if let i = p.assets.firstIndex(where: { $0.id == assetID }) { p.assets[i].words = words }
                }
                self.showToast("\(asset.name): \(words.count)개 단어 인식 완료")
                if self.spokenEditEnabled && !NaturalEdit.commands(self.project.timelineWords()).isEmpty { self.showNaturalEdit = true }
                // 자막이 비어 있으면 자동 생성
                if self.project.captions.isEmpty && !words.isEmpty {
                    if SpeechCheck.looksRepetitive(words.map(\.text)) {
                        self.showToast("같은 말이 반복돼 인식이 의심스러워 자막을 자동으로 만들지 않았습니다")
                    } else {
                        self.generateCaptions(confirm: false)
                    }
                }
            } catch {
                guard let self else { return }
                self.transcribing[assetID] = nil
                self.transcribeTasks[assetID] = nil
                if !(error is CancellationError) { self.alert = error.localizedDescription }
                else if self.project.asset(assetID)?.words?.isEmpty == false { self.showToast("음성 인식을 중지했습니다 (인식된 부분까지 남김)") }
            }
        }
    }

    func cancelTranscription(_ id: UUID) {
        transcribeTasks[id]?.cancel()
        transcribeTasks[id] = nil
        transcribing[id] = nil
    }

    /// 대본에서 선택한 단어 삭제 → 영상도 잘림
    func deleteWords(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let ranges = Project.deletionRanges(selected: ids, in: project.timelineWords())
        guard !ranges.isEmpty else { return }
        let removed = ranges.map { $0.upperBound - $0.lowerBound }.reduce(0, +)
        apply { $0.rippleDelete(ranges: ranges) }
        showToast(String(format: "%d개 단어 삭제 (%.1f초 잘림)", ids.count, removed))
    }

    func removeSilences(minGap: Double, keep: Double) {
        let ranges = project.silenceRanges(minGap: minGap, keep: keep)
        guard !ranges.isEmpty else { showToast("삭제할 무음 구간이 없습니다"); return }
        let total = ranges.map { $0.upperBound - $0.lowerBound }.reduce(0, +)
        apply { $0.rippleDelete(ranges: ranges) }
        showToast(String(format: "무음 %d곳 삭제 (%.1f초 단축)", ranges.count, total))
    }

    /// 기본 트랙에 쓰인 소리 있는 미디어의 음량 분석 (무음 컷용)
    func ensureLoudness() async -> Bool {
        let used = Set(project.tracks.first?.clips.compactMap(\.assetID) ?? [])
        let targets = project.assets.filter { used.contains($0.id) && $0.hasAudio && loudness[$0.id] == nil && !$0.isMissing }
        for a in targets {
            do { loudness[a.id] = try await SilenceDetector.loudness(url: a.url) } catch {
                alert = "오디오 분석 실패: \(a.name) — \(error.localizedDescription)"
                return false
            }
        }
        return true
    }

    /// 한 미디어의 10ms 음량 (없으면 계산해 둔다)
    func loudness(of a: MediaAsset) async -> [Float]? {
        if let l = loudness[a.id] { return l }
        guard a.hasAudio, !a.isMissing, let l = try? await SilenceDetector.loudness(url: a.url) else { return nil }
        loudness[a.id] = l
        return l
    }

    func audioSilenceRanges(_ settings: SilenceSettings) -> [ClosedRange<Double>] {
        project.audioSilenceRanges(loudness: loudness, settings: settings)
    }

    /// 기본 트랙 소리의 자동 기준 음량
    func autoSilenceThreshold() -> Double {
        let used = project.tracks.first?.clips.compactMap(\.assetID) ?? []
        let all = used.compactMap { loudness[$0] }.flatMap { $0 }
        return SilenceDetector.autoThreshold(all)
    }

    func applyCut(_ ranges: [ClosedRange<Double>], label: String) {
        silencePreview = []
        guard !ranges.isEmpty else { showToast("잘라낼 구간이 없습니다"); return }
        let total = ranges.map { $0.upperBound - $0.lowerBound }.reduce(0, +)
        apply { $0.rippleDelete(ranges: ranges) }
        showToast(String(format: "%@ %d곳 삭제 (%.1f초 단축)", label, ranges.count, total))
    }

    func removeFillers() {
        let ids = project.fillerWordIDs()
        guard !ids.isEmpty else { showToast("군더더기 말(음, 어…)을 찾지 못했습니다"); return }
        deleteWords(ids)
    }

    func updateWord(asset: UUID, word: UUID, text: String) {
        apply { $0.updateWord(asset: asset, word: word, text: text) }
    }

    func generateCaptions(confirm: Bool = true) {
        let caps = project.generatedCaptions()
        guard !caps.isEmpty else { alert = "대본이 없습니다. 먼저 음성 인식을 실행하세요."; return }
        if confirm && !project.captions.isEmpty {
            let a = NSAlert()
            a.messageText = "기존 자막을 대본으로 다시 만들까요?"
            a.informativeText = "직접 수정한 자막 내용은 사라집니다."
            a.addButton(withTitle: "다시 만들기"); a.addButton(withTitle: "취소")
            guard a.localized().runModal() == .alertFirstButtonReturn else { return }
        }
        apply { $0.captions = caps; $0.showCaptions = true }
        showToast("자막 \(caps.count)개 생성")
    }

    // MARK: 자막

    func selectCaption(_ id: UUID?) {
        if id != nil {
            selection = []
            selectedBlur = nil
            if markRange != nil { clearMarks() }
        }
        selectedCaption = id
    }

    func addCaption() {
        let t = time
        let c = Caption(start: t, end: t + 3, text: "새 자막")
        apply { $0.captions.append(c) }
        selectCaption(c.id)
        leftTab = .captions
    }

    /// 자막 삭제. '영상도 함께 삭제'가 켜져 있으면 그 말이 나오는 영상 구간도 함께 잘라낸다.
    func deleteCaptions(_ ids: Set<UUID>, withVideo: Bool? = nil) {
        guard !ids.isEmpty else { return }
        if withVideo ?? captionCutsVideo {
            let ranges = ids.compactMap { project.span(ofCaption: $0) }
            let total = Project.merge(ranges).map { $0.upperBound - $0.lowerBound }.reduce(0, +)
            apply { p in
                p.captions.removeAll { ids.contains($0.id) }
                p.rippleDelete(ranges: ranges)
            }
            showToast(String(format: "자막 %d개와 영상 %.1f초 삭제", ids.count, total))
        } else {
            apply { $0.captions.removeAll { ids.contains($0.id) } }
            showToast("자막 \(ids.count)개 삭제 (영상 유지)")
        }
        selectedCaption = nil
    }

    /// 자막 순서 바꾸기: 자막과 그 구간 영상을 함께 옮긴다
    func moveCaptions(from source: IndexSet, to destination: Int) {
        let sorted = project.captions.sorted { $0.start < $1.start }
        guard let si = source.first, sorted.indices.contains(si), destination != si, destination != si + 1,
              let span = project.span(ofCaption: sorted[si].id) else { return }
        let target: Double
        if destination >= sorted.count {
            target = project.span(ofCaption: sorted[sorted.count - 1].id)?.upperBound ?? project.duration
        } else {
            target = sorted[destination].start
        }
        apply { $0.moveRange(from: span.lowerBound, to: span.upperBound, insertAt: target) }
        showToast("순서를 바꿨습니다")
    }

    func updateCaption(_ id: UUID, key: String = "caption", _ f: (inout Caption) -> Void) {
        apply("\(key)-\(id)") { p in
            guard let i = p.captions.firstIndex(where: { $0.id == id }) else { return }
            f(&p.captions[i])
            if p.captions[i].end < p.captions[i].start + 0.1 { p.captions[i].end = p.captions[i].start + 0.1 }
        }
    }

    func updateProject(key: String, _ f: (inout Project) -> Void) {
        apply(key, f)
    }

    func importSRT() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText, .plainText]
        guard panel.runModal() == .OK, let url = panel.url,
              let text = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .utf16)) else { return }
        let caps = SRT.parse(text)
        guard !caps.isEmpty else { alert = "SRT 자막을 읽지 못했습니다."; return }
        apply { $0.captions = caps; $0.showCaptions = true }
        showToast("자막 \(caps.count)개 가져옴")
    }

    func exportSRT() {
        guard !project.captions.isEmpty else { alert = "자막이 없습니다."; return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
        panel.nameFieldStringValue = baseName + ".srt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try Exporter.exportSRT(project.captions, to: url); showToast("SRT 저장 완료") } catch { alert = error.localizedDescription }
    }

    func exportTranscript() {
        let text = project.transcriptText()
        guard !text.isEmpty else { alert = "대본이 없습니다."; return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = baseName + " 대본.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try text.write(to: url, atomically: true, encoding: .utf8); showToast("대본 저장 완료") } catch { alert = error.localizedDescription }
    }

    func snapshot() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = baseName + " \(TimeFormat.short(time).replacingOccurrences(of: ":", with: "-")).png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let p = project, t = time
        Task {
            do { try await Exporter.snapshot(project: p, time: t, to: url); showToast("장면을 PNG로 저장했습니다") } catch { alert = error.localizedDescription }
        }
    }

    var baseName: String {
        if let u = projectURL { return u.deletingPathExtension().lastPathComponent }
        if let first = project.tracks.first?.clips.first, let a = project.asset(first.assetID) {
            return (a.name as NSString).deletingPathExtension
        }
        return "EasyCut"
    }

    // MARK: 자동 저장

    private var autosaveTask: Task<Void, Never>?

    /// 저장한 적 없는 프로젝트를 보관하는 이 실행만의 복구용 파일
    nonisolated static var recoveryURL: URL { RecoveryFiles.ownURL }

    /// 편집이 멈추고 1.5초 뒤 저장 (연속 조작은 한 번만 저장).
    /// 자동 저장을 꺼도 새 프로젝트의 복구용 파일은 계속 보관한다.
    private func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            self?.autosaveNow()
        }
    }

    /// 지금 바로 자동 저장. 파일이 있으면(자동 저장이 켜져 있을 때만) 그 파일에, 없으면 복구용 파일에 쓴다.
    func autosaveNow() {
        autosaveTask?.cancel()
        guard dirty else { return }
        if let url = projectURL {
            guard autosaveEnabled, !externalChangePending else { return }
            if projectFileChangedOnDisk(url) {
                // 다른 곳에서 저장된 파일: 자동 저장을 멈추고 어떻게 할지 묻는다 (⌘S도 같은 질문)
                externalChangePending = true
                let asked = externalChangeAsks
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        // 그사이 ⌘S·종료 확인에서 이미 물었으면 다시 묻지 않는다
                        guard let self, self.externalChangePending, self.projectURL == url, self.externalChangeAsks == asked else { return }
                        self.save()
                    }
                }
                return
            }
            guard let data = encodedProject() else { return }
            do {
                // 백업을 못 남기면 원본을 덮어쓰지 않는다 (창 제목의 '편집됨' 유지, ⌘S로는 저장 가능)
                guard backupBeforeFirstAutosave(url) else { return }
                try data.write(to: url, options: .atomic)
                projectFileDate = RecoveryFiles.modificationDate(url)
                dirty = false
            } catch {
                showToast("자동 저장 실패: \(error.localizedDescription)")
            }
        } else {
            saveRecoveryNow()
        }
    }

    /// 새 프로젝트를 이 실행의 복구용 파일에 보관 (창 제목의 '편집됨'은 유지)
    @discardableResult
    func saveRecoveryNow() -> Bool {
        guard projectURL == nil, dirty, let data = encodedProject() else { return false }
        do {
            try RecoveryFiles.write(data)
            return true
        } catch {
            return false
        }
    }

    /// 업데이트로 재실행하기 전에 현재 변경이 디스크에 남았는지 확인한다.
    func preserveForUpdate() -> Bool {
        guard dirty else { return true }
        if projectURL == nil { return saveRecoveryNow() }
        autosaveNow()
        return !dirty
    }

    private func encodedProject() -> Data? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return try? enc.encode(project)
    }

    // MARK: 다른 곳에서 바뀐 프로젝트 파일

    enum ExternalChangeChoice { case overwrite, saveAs, reopen, cancel }

    /// 셀프테스트에서 대화상자 대신 답을 고른다
    var externalChangeResponder: ((URL) -> ExternalChangeChoice)?

    /// 열거나 저장한 뒤 다른 EasyCut·다른 Mac(동기화 폴더)이 파일을 바꿨는지
    func projectFileChangedOnDisk(_ url: URL) -> Bool {
        guard let known = projectFileDate, let now = RecoveryFiles.modificationDate(url) else { return false }
        return abs(now.timeIntervalSince(known)) > 0.000_5
    }

    nonisolated static func externalVersionURL(for url: URL) -> URL {
        URL(fileURLWithPath: url.path + ".other.bak")
    }

    /// 덮어쓰기 전에 다른 곳에서 저장한 내용을 `이름.easycut.other.bak`으로 남긴다
    private func keepExternalVersion(_ url: URL) {
        let copy = Self.externalVersionURL(for: url)
        try? FileManager.default.removeItem(at: copy)
        try? FileManager.default.copyItem(at: url, to: copy)
    }

    private var externalChangeAsks = 0

    private func askAboutExternalChange(_ url: URL) -> ExternalChangeChoice {
        externalChangeAsks += 1
        if let r = externalChangeResponder { return r(url) }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "다른 곳에서 프로젝트 파일이 바뀌었습니다"
        a.informativeText = "\(url.lastPathComponent) 파일을 다른 EasyCut 창이나 다른 Mac(동기화 폴더)에서 저장한 것 같습니다. 덮어쓰지 않도록 자동 저장을 멈췄습니다.\n덮어쓰면 다른 곳의 내용은 .other.bak 파일로 남깁니다. 다시 열면 이 창의 저장하지 않은 변경은 사라집니다."
        a.addButton(withTitle: "덮어쓰기")
        a.addButton(withTitle: "다른 이름으로 저장…")
        a.addButton(withTitle: "다시 열기")
        a.addButton(withTitle: "취소")
        switch a.localized().runModal() {
        case .alertFirstButtonReturn: return .overwrite
        case .alertSecondButtonReturn: return .saveAs
        case .alertThirdButtonReturn: return .reopen
        default: return .cancel
        }
    }

    /// 이번 실행에서 자동 저장으로 처음 덮어쓰기 전, 연 파일을 `이름.easycut.bak`으로 한 번 남긴다.
    /// 녹화 삽입·AI 편집처럼 사용자가 저장하지 않은 변경이 원본을 바로 바꿔도 되돌릴 수 있게.
    private var autosaveBackedUp: Set<String> = []

    @discardableResult
    func backupBeforeFirstAutosave(_ url: URL) -> Bool {
        guard !autosaveBackedUp.contains(url.path) else { return true }
        guard FileManager.default.fileExists(atPath: url.path) else { autosaveBackedUp.insert(url.path); return true }
        let bak = Self.autosaveBackupURL(for: url)
        do {
            if FileManager.default.fileExists(atPath: bak.path) { try FileManager.default.removeItem(at: bak) }
            try FileManager.default.copyItem(at: url, to: bak)
            autosaveBackedUp.insert(url.path)
            return true
        } catch {
            showToast("자동 저장 전 백업 실패: \(error.localizedDescription)")
            return false
        }
    }

    nonisolated static func autosaveBackupURL(for url: URL) -> URL {
        url.appendingPathExtension("bak")
    }

    /// 이 실행의 복구용 파일만 지운다
    func clearRecovery() {
        RecoveryFiles.clearOwn()
    }

    /// 셀프테스트에서 복구 대화상자 대신 답한다 (true = 복구)
    var recoveryResponder: ((URL, Project) -> Bool)?

    /// 끝난 실행(강제 종료 등)이 저장하지 않고 남긴 프로젝트가 있으면 가장 최근 것 하나를 복구할지 묻는다.
    /// 실행 중인 다른 EasyCut의 복구 파일은 건드리지 않고, 나머지는 다음 실행에 다시 묻는다.
    func offerRecovery() {
        guard projectURL == nil, !dirty, project.assets.isEmpty else { return }
        RecoveryFiles.removeStaleLocks()
        for url in RecoveryFiles.leftovers() {
            // 읽을 수 없는 파일은 지우지 않고 건너뛴다
            guard let data = try? Data(contentsOf: url), let p = try? JSONDecoder().decode(Project.self, from: data) else { continue }
            let restore: Bool
            if let r = recoveryResponder {
                restore = r(url, p)
            } else {
                let a = NSAlert()
                a.messageText = "저장하지 않은 프로젝트가 있습니다"
                let when = RecoveryFiles.modificationDate(url)
                    .map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) } ?? ""
                a.informativeText = "\(when)에 자동으로 보관된 작업(미디어 \(p.assets.count)개, 길이 \(TimeFormat.clock(p.duration)))을 다시 열까요?"
                a.addButton(withTitle: "복구")
                a.addButton(withTitle: "버리기")
                restore = a.localized().runModal() == .alertFirstButtonReturn
            }
            guard restore else { RecoveryFiles.remove(url); return }
            // 이 실행의 복구 파일로 먼저 옮겨 담은 뒤에 지난 파일을 지운다 (옮기지 못하면 남겨 둔다)
            if (try? RecoveryFiles.write(data)) != nil { RecoveryFiles.remove(url) }
            resetEditingState()
            project = p
            projectURL = nil
            dirty = true
            timelineVersion += 1
            for a in p.assets { media.prepare(a) }
            scheduleRebuild(immediate: true)
            restoreConvertedAssets()
            showToast("복구했습니다. ⌘S로 저장하세요")
            return
        }
    }

    var windowTitle: String {
        "\(projectURL?.deletingPathExtension().lastPathComponent ?? L("새 프로젝트"))\(dirty ? L(" — 편집됨") : "")"
    }
}
