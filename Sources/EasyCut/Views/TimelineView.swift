import SwiftUI
import AppKit
import Combine

/// 멀티 트랙 타임라인 (AppKit 커스텀 뷰: 긴 영상도 보이는 부분만 그린다)
struct TimelineContainer: NSViewRepresentable {
    @ObservedObject var store: EditorStore

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        // Reserve a permanent gutter, independent of macOS overlay-scrollbar preference.
        scroll.scrollerStyle = .legacy
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.timelineBG
        let view = TimelineNSView(store: store)
        scroll.documentView = view
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(view, selector: #selector(TimelineNSView.scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        view.refreshSize()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? TimelineNSView)?.refreshSize()
        scroll.documentView?.needsDisplay = true
    }
}

final class TimelineNSView: NSView {
    unowned let store: EditorStore
    private var bag: Set<AnyCancellable> = []

    // 레이아웃
    let headerW: CGFloat = 116
    let rulerH: CGFloat = 26
    let captionH: CGFloat = 30
    var trackH: CGFloat { CGFloat(store.trackHeight) }
    /// 트랙이 낮으면 이름과 아이콘을 한 줄에 놓는다
    private var compactHeader: Bool { trackH < 52 }
    private func iconOrigin(track ti: Int, mute: Bool) -> NSPoint {
        let y = rowY(track: ti)
        if compactHeader { return NSPoint(x: mute ? 52 : 76, y: y + (trackH - 16) / 2) }
        return NSPoint(x: mute ? 10 : 36, y: y + 30)
    }
    let edgeW: CGFloat = 7

    // 드래그 상태
    private enum Drag {
        case scrub
        case move(id: UUID, grabDT: Double, origStart: Double, origTrack: Int, dt: Double, dTrack: Int)
        case trim(id: UUID, left: Bool, dt: Double)
        case captionMove(id: UUID, dt: Double)
        case captionTrim(id: UUID, left: Bool, dt: Double)
        case marquee(from: NSPoint, to: NSPoint)
        case range(from: Double)
    }
    private var drag: Drag?
    private var mouseDownPoint: NSPoint = .zero
    private var dropIndicator: (track: Int, time: Double)?
    private var lastPlayheadX: CGFloat = -1
    private var symbols: [String: NSImage] = [:]

    init(store: EditorStore) {
        self.store = store
        super.init(frame: .zero)
        registerForDraggedTypes([.string, .fileURL])
        store.player.$time
            .receive(on: RunLoop.main)
            .sink { [weak self] t in self?.playheadMoved(t) }
            .store(in: &bag)
        store.media.$version
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.needsDisplay = true }
            .store(in: &bag)
        Publishers.Merge4(store.$selection.map { _ in () }, store.$selectedCaption.map { _ in () },
                          store.$markIn.map { _ in () }, store.$markOut.map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.needsDisplay = true }
            .store(in: &bag)
        store.$silencePreview
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.needsDisplay = true }
            .store(in: &bag)
        store.$zoom
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.zoomChanged() } }
            .store(in: &bag)
        store.$project.dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.window?.invalidateCursorRects(for: self)
            }
            .store(in: &bag)
        store.$trackHeight
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.refreshSize()
                    self.needsDisplay = true
                    self.window?.invalidateCursorRects(for: self)
                }
            }
            .store(in: &bag)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var project: Project { store.project }
    var zoom: CGFloat { CGFloat(store.zoom) }

    func x(_ t: Double) -> CGFloat { headerW + CGFloat(t) * zoom }
    func t(_ x: CGFloat) -> Double { max(0, Double((x - headerW) / zoom)) }

    /// 트랙 인덱스 → 행의 y (위에서부터: 자막 행, 가장 위 트랙 … 트랙 1)
    func rowY(track ti: Int) -> CGFloat {
        rulerH + captionH + CGFloat(project.tracks.count - 1 - ti) * trackH
    }

    func track(atY y: CGFloat) -> Int? {
        let rel = y - rulerH - captionH
        guard rel >= 0 else { return nil }
        let row = Int(rel / trackH)
        let ti = project.tracks.count - 1 - row
        return ti
    }

    func refreshSize() {
        guard let clip = enclosingScrollView?.contentView else { return }
        let dur = max(project.duration, store.player.duration) + 30
        let w = max(clip.bounds.width, x(dur) + 200)
        let h = max(clip.bounds.height, rulerH + captionH + CGFloat(project.tracks.count) * trackH + trackH)
        if abs(frame.width - w) > 0.5 || abs(frame.height - h) > 0.5 {
            setFrameSize(NSSize(width: w, height: h))
        }
    }

    @objc func scrolled() {
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    private func zoomChanged() {
        guard let clip = enclosingScrollView?.contentView else { return }
        // 전체 길이가 들어오면 재생헤드가 후반부에 있어도 0초부터 보여 준다.
        let px = x(store.time)
        refreshSize()
        let target = x(project.duration) <= clip.bounds.width ? 0 : max(0, px - clip.bounds.width * 0.4)
        clip.scroll(to: NSPoint(x: min(target, max(0, frame.width - clip.bounds.width)), y: clip.bounds.origin.y))
        enclosingScrollView?.reflectScrolledClipView(clip)
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    private func playheadMoved(_ time: Double) {
        let px = x(time)
        guard abs(px - lastPlayheadX) >= 0.5 else { return }
        let vis = visibleRect
        setNeedsDisplay(NSRect(x: lastPlayheadX - 8, y: vis.minY, width: 16, height: vis.height))
        setNeedsDisplay(NSRect(x: px - 8, y: vis.minY, width: 16, height: vis.height))
        // 시간 표시가 있는 눈금자 영역도 다시 그림
        setNeedsDisplay(NSRect(x: vis.minX, y: vis.minY, width: vis.width, height: rulerH))
        lastPlayheadX = px
        if store.player.isPlaying && store.followPlayhead, drag == nil, let clip = enclosingScrollView?.contentView {
            let b = clip.bounds
            if px > b.maxX - 40 || px < b.minX + headerW {
                if b.minX == 0, x(project.duration) <= b.width { return }
                refreshSize()
                clip.scroll(to: NSPoint(x: max(0, px - headerW - 40), y: b.origin.y))
                enclosingScrollView?.reflectScrolledClipView(clip)
                needsDisplay = true
            }
        }
    }

    // MARK: 그리기

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let vis = visibleRect
        Theme.timelineBG.setFill()
        dirtyRect.fill()

        let p = project
        // 트랙 행 배경
        for ti in p.tracks.indices {
            let y = rowY(track: ti)
            let r = NSRect(x: vis.minX, y: y, width: vis.width, height: trackH)
            guard r.intersects(dirtyRect) else { continue }
            (ti % 2 == 0 ? Theme.rowA : Theme.rowB).setFill()
            r.fill()
            Theme.gridLine.setFill()
            NSRect(x: vis.minX, y: y + trackH - 1, width: vis.width, height: 1).fill()
        }
        // 자막 행
        let capRow = NSRect(x: vis.minX, y: rulerH, width: vis.width, height: captionH)
        Theme.captionRow.setFill()
        capRow.fill()
        let step = rulerStep
        let bottom = min(vis.maxY, rowY(track: 0) + trackH)
        if bottom > dirtyRect.minY {
            // 빈 트랙에서도 영상·자막의 시작 지점을 같은 눈금에 맞출 수 있게 한다.
            Theme.rulerTick.withAlphaComponent(0.18).setFill()
            for index in tickIndices(in: vis, step: step) {
                let px = x(Double(index) * step).rounded()
                NSRect(x: px, y: rulerH, width: 1, height: bottom - rulerH).fill()
            }
        }

        drawCaptions(p, dirtyRect)
        drawClips(p, dirtyRect, ctx)

        // 무음 컷 미리보기
        if !store.silencePreview.isEmpty {
            let top = rulerH
            for r in store.silencePreview {
                let rr = NSRect(x: x(r.lowerBound), y: top, width: max(1, CGFloat(r.upperBound - r.lowerBound) * zoom), height: vis.maxY - top)
                guard rr.intersects(dirtyRect) else { continue }
                NSColor.systemRed.withAlphaComponent(0.28).setFill()
                rr.fill()
                NSColor.systemRed.withAlphaComponent(0.8).setFill()
                NSRect(x: rr.minX, y: top, width: rr.width, height: 3).fill()
            }
        }

        // 기본 트랙에서 끌면 끼워 넣을 위치를 노란 선으로 보여 준다
        if let (tIns, ti) = reorderTarget() {
            Theme.handle.setFill()
            NSRect(x: x(tIns) - 1.5, y: rowY(track: ti) - 2, width: 3, height: trackH + 4).fill()
        }

        if let d = dropIndicator {
            Theme.accent.withAlphaComponent(0.13).setFill()
            NSRect(x: vis.minX, y: rowY(track: d.track), width: vis.width, height: trackH - 1).fill()
            Theme.accent.setFill()
            NSRect(x: x(d.time) - 1, y: rowY(track: d.track), width: 3, height: trackH).fill()
        }
        if case .marquee(let a, let b) = drag {
            let r = NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            Theme.accent.withAlphaComponent(0.15).setFill(); r.fill()
            Theme.accent.setStroke(); NSBezierPath(rect: r).stroke()
        }

        drawRuler(vis, step: step)
        drawMarks(vis)
        drawHeaders(p, vis)
        drawPlayhead(vis)
    }

    /// 기본 트랙(트랙 1) 클립을 ⌥ 없이 끄는 중이면 순서 바꾸기(끼워 넣기) 위치
    private var freeMove = false
    private var marqueeBase: Set<UUID> = []
    private var lastPointerT: Double = 0

    private func reorderTarget() -> (Double, Int)? {
        guard case .move(let id, _, _, let origTrack, _, let dTrack) = drag, origTrack == 0, dTrack == 0, !freeMove,
              store.selection.count <= 1, let c = project.clip(id) else { return nil }
        guard let t = project.insertionPoint(track: 0, excluding: id, pointer: lastPointerT),
              t < c.start - Project.eps || t > c.end + Project.eps else { return nil }
        return (t, 0)
    }

    private var rulerStep: Double {
        let steps: [Double] = [0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600]
        return steps.first { CGFloat($0) * zoom >= 80 } ?? 3600
    }

    // 소수 간격을 반복해서 더하면 4초가 3.999…가 되어 0:03으로 표시될 수 있다.
    private func tickIndices(in vis: NSRect, step: Double) -> ClosedRange<Int> {
        let first = Int((t(vis.minX + headerW) / step).rounded(.down))
        let last = Int((t(vis.maxX) / step).rounded(.up))
        return first...max(first, last)
    }

    private func drawRuler(_ vis: NSRect, step: Double) {
        let r = NSRect(x: vis.minX, y: vis.minY, width: vis.width, height: rulerH)
        Theme.ruler.setFill()
        r.fill()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: Theme.rulerText]
        let minorColor = Theme.rulerTick.withAlphaComponent(0.7)
        for index in tickIndices(in: vis, step: step) {
            let time = Double(index) * step
            let px = x(time).rounded()
            Theme.rulerTick.setFill()
            NSRect(x: px, y: r.maxY - 10, width: 1, height: 10).fill()
            minorColor.setFill()
            for offset in 1...4 {
                let minorX = x(time + Double(offset) * step / 5).rounded()
                NSRect(x: minorX, y: r.maxY - 5, width: 1, height: 5).fill()
            }
            let label = TimeFormat.short(time) + (step < 1 ? ".\(Int((time * 10).rounded()) % 10)" : "")
            (label as NSString).draw(at: NSPoint(x: px + 5, y: r.minY + 2), withAttributes: attrs)
        }
    }

    // 구간은 클립과 썸네일 위에도 보이게 한다. 끝점만 먼저 찍은 경우도 표시한다.
    private func drawMarks(_ vis: NSRect) {
        if let range = store.markRange {
            let start = x(range.lowerBound), width = CGFloat(range.upperBound - range.lowerBound) * zoom
            Theme.markRange.setFill()
            NSRect(x: start, y: vis.minY, width: width, height: vis.height).fill()
            Theme.accent.setFill()
            NSRect(x: start, y: vis.minY, width: width, height: 2).fill()
        }
        Theme.accent.setFill()
        for time in [store.markIn, store.markOut].compactMap({ $0 }) {
            NSRect(x: x(time).rounded() - 1, y: vis.minY, width: 2, height: vis.height).fill()
        }
    }

    private func drawHeaders(_ p: Project, _ vis: NSRect) {
        let bg = NSRect(x: vis.minX, y: vis.minY, width: headerW, height: vis.height)
        Theme.header.setFill()
        bg.fill()
        Theme.gridLine.setFill()
        NSRect(x: vis.minX + headerW - 1, y: vis.minY, width: 1, height: vis.height).fill()

        func drawRow(_ y: CGFloat, height: CGFloat, selected: Bool) {
            if selected {
                Theme.accent.withAlphaComponent(0.14).setFill()
                NSRect(x: vis.minX, y: y, width: headerW - 1, height: height).fill()
                Theme.accent.setFill()
                NSRect(x: vis.minX, y: y, width: 3, height: height).fill()
            }
            Theme.gridLine.setFill()
            NSRect(x: vis.minX, y: y + height - 1, width: headerW, height: 1).fill()
        }

        let title: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: compactHeader ? 11 : 12, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.9)
        ]
        drawRow(rulerH, height: captionH, selected: store.selectedCaption != nil)
        (L("자막") as NSString).draw(at: NSPoint(x: vis.minX + 10, y: rulerH + 7), withAttributes: title)
        let capToggle = L(p.showCaptions ? "표시" : "숨김") as NSString
        let state: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium),
                                                    .foregroundColor: p.showCaptions ? Theme.rulerText : Theme.playhead]
        capToggle.draw(at: NSPoint(x: bg.maxX - capToggle.size(withAttributes: state).width - 10, y: rulerH + 8), withAttributes: state)

        for (ti, tr) in p.tracks.enumerated() {
            let y = rowY(track: ti)
            guard y < vis.maxY, y + trackH > vis.minY + rulerH else { continue }
            let selected = dropIndicator?.track == ti || (!store.selection.isEmpty && tr.clips.contains { store.selection.contains($0.id) })
            drawRow(y, height: trackH, selected: selected)
            let titleRect = NSRect(x: vis.minX + 10, y: compactHeader ? y + (trackH - 14) / 2 : y + 7,
                                   width: compactHeader ? 40 : headerW - 20, height: 17)
            (L(tr.name) as NSString).draw(with: titleRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: title)
            let m = iconOrigin(track: ti, mute: true), h = iconOrigin(track: ti, mute: false)
            drawSymbol(tr.muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                       in: NSRect(x: vis.minX + m.x, y: m.y + 1, width: 17, height: 14), off: tr.muted)
            drawSymbol(tr.hidden ? "eye.slash.fill" : "eye.fill",
                       in: NSRect(x: vis.minX + h.x, y: h.y + 1, width: 17, height: 14), off: tr.hidden)
        }
        // 눈금자 왼쪽 모서리
        Theme.ruler.setFill()
        NSRect(x: vis.minX, y: vis.minY, width: headerW, height: rulerH).fill()
        let tc: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: Theme.playhead]
        (TimeFormat.clock(store.time) as NSString).draw(at: NSPoint(x: vis.minX + 10, y: vis.minY + 5), withAttributes: tc)
    }

    // 재생 중 반복되는 작은 기호는 한 번만 색칠하고 원래 종횡비를 유지한다.
    private func drawSymbol(_ name: String, in rect: NSRect, off: Bool = false) {
        let key = off ? name + "-off" : name
        if symbols[key] == nil {
            symbols[key] = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))?
                .tinted(off ? Theme.playhead : NSColor.white)
        }
        guard let image = symbols[key], image.size.width > 0, image.size.height > 0 else { return }
        let scale = min(rect.width / image.size.width, rect.height / image.size.height)
        let w = image.size.width * scale, h = image.size.height * scale
        let target = NSRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: off ? 1 : 0.82, respectFlipped: true, hints: nil)
    }

    private func headerIconHit(_ pt: NSPoint) -> (track: Int, mute: Bool)? {
        guard let ti = track(atY: pt.y), project.tracks.indices.contains(ti) else { return nil }
        let lx = pt.x - visibleRect.minX
        for mute in [true, false] {
            let o = iconOrigin(track: ti, mute: mute)
            if NSRect(x: o.x - 4, y: o.y - 4, width: 26, height: 24).contains(NSPoint(x: lx, y: pt.y)) { return (ti, mute) }
        }
        return nil
    }

    private func drawPlayhead(_ vis: NSRect) {
        let px = x(store.time)
        guard px >= vis.minX + headerW, px <= vis.maxX else { return }
        Theme.playhead.setFill()
        NSRect(x: px - 0.5, y: vis.minY, width: 2, height: vis.height).fill()
        let tri = NSBezierPath()
        tri.move(to: NSPoint(x: px - 6, y: vis.minY + rulerH - 10))
        tri.line(to: NSPoint(x: px + 7, y: vis.minY + rulerH - 10))
        tri.line(to: NSPoint(x: px + 0.5, y: vis.minY + rulerH))
        tri.close()
        tri.fill()
        lastPlayheadX = px
    }

    /// 드래그 중 미리보기 반영한 클립 위치
    private func displayed(_ c: Clip, track ti: Int) -> (clip: Clip, track: Int) {
        guard let drag else { return (c, ti) }
        switch drag {
        case .move(let id, _, _, _, let dt, let dTrack) where store.selection.contains(c.id) || id == c.id:
            var n = c
            n.start = max(0, c.start + dt)
            return (n, max(0, min(project.tracks.count - 1, ti + dTrack)))
        case .trim(let id, let left, let dt) where id == c.id:
            var n = c
            if left {
                let s = min(c.end - Project.minClipDuration, max(0, c.start + dt))
                if n.kind == .media, project.asset(n.assetID)?.kind != .image {
                    let s2 = max(s, c.start - c.sourceIn / c.speed)
                    n.sourceIn = c.sourceTime(atTimeline: s2); n.start = s2
                } else { n.start = s; n.sourceOut = c.end - s; n.sourceIn = 0 }
            } else {
                var e = max(c.start + Project.minClipDuration, c.end + dt)
                if n.kind == .media, let a = project.asset(n.assetID), a.kind != .image { e = min(e, c.timelineTime(atSource: a.duration)) }
                n.sourceOut = c.sourceTime(atTimeline: e)
            }
            return (n, ti)
        default:
            return (c, ti)
        }
    }

    private static let titleHeight: CGFloat = 18

    /// 제목 띠를 제외한 공간을 사용하며 영상의 파형도 트랙 높이에 따라 커진다.
    static func waveformHeight(clipHeight: CGFloat, audioOnly: Bool) -> CGFloat {
        let available = max(1, clipHeight - titleHeight - 2)
        return audioOnly ? available : min(available, max(28, available * 0.85))
    }

    private func drawClips(_ p: Project, _ dirty: NSRect, _ ctx: CGContext) {
        let nameAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.white]
        let leftEdge = visibleRect.minX + headerW
        for (ti0, tr) in p.tracks.enumerated() {
            for c0 in tr.clips {
                let (c, ti) = displayed(c0, track: ti0)
                let r = NSRect(x: x(c.start), y: rowY(track: ti) + 3, width: max(2, CGFloat(c.duration) * zoom), height: trackH - 6)
                guard r.intersects(dirty) else { continue }
                let asset = p.asset(c.assetID)
                let kind: MediaKind? = c.kind == .text ? nil : asset?.kind
                let color: NSColor = {
                    if c.kind == .text { return Theme.textClip }
                    switch kind { case .video: return Theme.videoClip; case .audio: return Theme.audioClip; case .image: return Theme.imageClip; default: return .gray }
                }()
                let path = NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5)
                ctx.saveGState()
                path.addClip()
                color.withAlphaComponent(tr.hidden ? 0.35 : 1).setFill()
                r.fill()
                let visibleX = r.intersection(dirty.insetBy(dx: -150, dy: 0))

                // 썸네일
                if let asset, kind == .video || kind == .image {
                    let thumbRect = NSRect(x: r.minX, y: r.minY + Self.titleHeight, width: r.width, height: r.height - Self.titleHeight)
                    let thumbW = thumbRect.height * 16 / 9
                    if thumbW > 4 {
                        var sx = max(r.minX, floor((visibleX.minX - r.minX) / thumbW) * thumbW + r.minX)
                        while sx < min(r.maxX, visibleX.maxX) {
                            let src = kind == .image ? 0 : c.sourceTime(atTimeline: t(sx + thumbW / 2))
                            if let img = store.media.thumb(asset.id, at: src) {
                                let iw = CGFloat(img.width), ih = CGFloat(img.height)
                                let h = thumbRect.height, w = min(thumbW, h * iw / max(1, ih))
                                ctx.saveGState()
                                ctx.translateBy(x: sx, y: thumbRect.maxY)
                                ctx.scaleBy(x: 1, y: -1)
                                ctx.setAlpha(tr.hidden ? 0.28 : 0.85)
                                ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
                                ctx.restoreGState()
                            }
                            sx += thumbW
                        }
                    }
                }
                // 파형
                if let asset, kind == .audio || kind == .video, let wave = store.media.waveforms[asset.id], !wave.isEmpty {
                    let h = Self.waveformHeight(clipHeight: r.height, audioOnly: kind == .audio)
                    let baseY = r.maxY - 2
                    let mid = baseY - h / 2
                    if kind == .video {
                        Theme.ruler.withAlphaComponent(0.5).setFill()
                        NSRect(x: r.minX, y: baseY - h, width: r.width, height: h).fill()
                    }
                    let waveColor = kind == .audio ? NSColor.white : Theme.c(143, 245, 218)
                    waveColor.withAlphaComponent(tr.muted ? 0.4 : 0.86).setFill()
                    var px = max(r.minX, visibleX.minX)
                    let end = min(r.maxX, visibleX.maxX)
                    let volScale = CGFloat(min(1.5, c.volume))
                    while px < end {
                        let s0 = c.sourceTime(atTimeline: t(px)), s1 = c.sourceTime(atTimeline: t(px + 2))
                        let i0 = max(0, Int(s0 * MediaCache.waveRate)), i1 = min(wave.count, max(i0 + 1, Int(s1 * MediaCache.waveRate)))
                        var peak: Float = 0
                        if i0 < wave.count { for i in i0..<i1 { peak = max(peak, wave[i]) } }
                        let ph = min(h, max(1, CGFloat(peak) * h * volScale * (tr.muted ? 0.3 : 1)))
                        NSRect(x: px, y: mid - ph / 2, width: 1.5, height: ph).fill()
                        px += 2
                    }
                }
                // 전환 효과 구간을 클립 아래쪽에 표시한다.
                for (settings, entrance) in [(c.transitionIn, true), (c.transitionOut, false)] {
                    guard let settings else { continue }
                    let width = min(r.width / 2, CGFloat(settings.clampedDuration(for: c.duration)) * zoom)
                    guard width > 0.5 else { continue }
                    NSColor.systemPurple.withAlphaComponent(0.8).setFill()
                    let fx = entrance ? r.minX : r.maxX - width
                    NSRect(x: fx, y: r.maxY - 8, width: width, height: 5).fill()
                }
                // 가로로 스크롤해도 이름이 고정 헤더에 가리지 않도록 보이는 시작점에 맞춘다.
                Theme.ruler.withAlphaComponent(0.32).setFill()
                NSRect(x: r.minX, y: r.minY, width: r.width, height: Self.titleHeight).fill()
                var labelX = max(r.minX, leftEdge) + 7
                if r.maxX - labelX > 14 {
                    var icons: [String] = []
                    if c.groupID != nil { icons.append("link") }
                    if asset?.words != nil { icons.append("text.bubble.fill") }
                    if c.kind == .text {
                        icons.append((c.textStyle.animation ?? TextAnimation.none) == .none ? "textformat" : "sparkles")
                    } else if icons.isEmpty, let kind {
                        switch kind {
                        case .video: icons.append("film")
                        case .audio: icons.append("waveform")
                        case .image: icons.append("photo")
                        }
                    }
                    for icon in icons where r.maxX - labelX >= 48 {
                        drawSymbol(icon, in: NSRect(x: labelX, y: r.minY + 4, width: 13, height: 11))
                        labelX += 17
                    }
                    var label = c.kind == .text ? c.text.replacingOccurrences(of: "\n", with: " ") : (asset?.name ?? L("(없음)"))
                    if abs(c.speed - 1) > 0.001 { label = Self.speedLabel(c.speed) + "  " + label }
                    let title = NSRect(x: labelX, y: r.minY + 2, width: r.maxX - labelX - 5, height: Self.titleHeight - 2)
                    (label as NSString).draw(with: title, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: nameAttrs)
                }
                ctx.restoreGState()

                drawOutline(r, selected: store.selection.contains(c.id), canTrim: c.groupID == nil)
                // 그룹: 아래쪽 청록 띠
                if c.groupID != nil {
                    NSColor.systemTeal.setFill()
                    NSRect(x: r.minX + 2, y: r.maxY - 4, width: max(0, r.width - 4), height: 3).fill()
                }
            }
        }
    }

    static func speedLabel(_ s: Double) -> String {
        s == s.rounded() ? "\(Int(s))x" : String(format: "%.2gx", s)
    }

    private func displayedCaption(_ c: Caption) -> Caption {
        guard let drag else { return c }
        var n = c
        switch drag {
        case .captionMove(let id, let dt) where id == c.id:
            let d = max(-c.start, dt)
            n.start += d; n.end += d
        case .captionTrim(let id, let left, let dt) where id == c.id:
            if left { n.start = min(c.end - 0.1, max(0, c.start + dt)) } else { n.end = max(c.start + 0.1, c.end + dt) }
        default: break
        }
        return n
    }

    // 선택 테두리는 자막과 클립에 공통 적용하고 실제로 트림 가능한 곳만 손잡이를 그린다.
    private func drawOutline(_ r: NSRect, selected: Bool, canTrim: Bool) {
        let weight: CGFloat = selected ? min(2, r.width / 2) : 1
        let outline = NSBezierPath(roundedRect: r.insetBy(dx: weight / 2, dy: weight / 2), xRadius: 4, yRadius: 4)
        (selected ? Theme.handle : Theme.gridLine.withAlphaComponent(0.8)).setStroke()
        outline.lineWidth = weight
        outline.stroke()
        guard selected, canTrim, r.width >= 20 else { return }
        let height = min(24, r.height * 0.45)
        Theme.handle.setFill()
        for x in [r.minX, r.maxX - 5] {
            NSBezierPath(roundedRect: NSRect(x: x, y: r.midY - height / 2, width: 5, height: height),
                         xRadius: 2, yRadius: 2).fill()
        }
    }

    private func drawCaptions(_ p: Project, _ dirty: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: NSColor.white]
        let leftEdge = visibleRect.minX + headerW
        for c0 in p.captions {
            let c = displayedCaption(c0)
            let r = NSRect(x: x(c.start), y: rulerH + 4, width: max(2, CGFloat(c.end - c.start) * zoom), height: captionH - 8)
            guard r.intersects(dirty) else { continue }
            let sel = store.selectedCaption == c.id
            (sel ? Theme.captionClipSel : Theme.captionClip).setFill()
            NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
            let inset: CGFloat = sel ? 7 : 5
            let start = max(r.minX, leftEdge) + inset
            if r.maxX - start > inset + 8 {
                let text = c.text.replacingOccurrences(of: "\n", with: " ")
                let title = NSRect(x: start, y: r.minY + 3, width: r.maxX - start - inset, height: r.height - 6)
                (text as NSString).draw(with: title, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
            }
            drawOutline(r, selected: sel, canTrim: true)
        }
    }

    // MARK: 마우스

    private func clipHit(_ pt: NSPoint) -> (clip: Clip, track: Int, edge: Int)? {
        guard let ti = track(atY: pt.y), project.tracks.indices.contains(ti) else { return nil }
        let y = rowY(track: ti)
        guard pt.y >= y + 3, pt.y <= y + trackH - 3 else { return nil }
        for c in project.tracks[ti].clips.reversed() {
            let x0 = x(c.start), x1 = x(c.end)
            if pt.x >= x0 - 2 && pt.x <= x1 + 2 {
                let edgeZone = min(edgeW, (x1 - x0) / 3)
                let edge = pt.x <= x0 + edgeZone ? -1 : (pt.x >= x1 - edgeZone ? 1 : 0)
                return (c, ti, edge)
            }
        }
        return nil
    }

    private func captionHit(_ pt: NSPoint) -> (Caption, Int)? {
        guard pt.y >= rulerH, pt.y < rulerH + captionH else { return nil }
        for c in project.captions {
            let x0 = x(c.start), x1 = x(c.end)
            if pt.x >= x0 - 2 && pt.x <= x1 + 2 {
                let z = min(edgeW, (x1 - x0) / 3)
                return (c, pt.x <= x0 + z ? -1 : (pt.x >= x1 - z ? 1 : 0))
            }
        }
        return nil
    }

    // 스크롤할 때 고정 헤더와 눈금자 뒤에 가려진 항목은 조작할 수 없다.
    private var visibleEditingRect: NSRect {
        let vis = visibleRect
        return NSRect(x: vis.minX + headerW, y: vis.minY + rulerH,
                      width: max(0, vis.width - headerW), height: max(0, vis.height - rulerH))
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let area = visibleEditingRect
        func addEdges(_ start: Double, _ end: Double, y: CGFloat, height: CGFloat) {
            let x0 = x(start), x1 = x(end)
            guard x1 > area.minX, x0 < area.maxX, x1 > x0 else { return }
            let z = min(edgeW, (x1 - x0) / 3)
            for left in [x0, x1 - z] {
                let edge = NSRect(x: left, y: y, width: z, height: height).intersection(area)
                if !edge.isEmpty { addCursorRect(edge, cursor: .resizeLeftRight) }
            }
        }
        if area.minY < rulerH + captionH {
            for c in project.captions { addEdges(c.start, c.end, y: rulerH + 4, height: captionH - 8) }
        }
        for (ti, tr) in project.tracks.enumerated() {
            let y = rowY(track: ti)
            guard y < area.maxY, y + trackH > area.minY else { continue }
            for c in tr.clips where c.groupID == nil {
                addEdges(c.start, c.end, y: y + 3, height: trackH - 6)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        mouseDownPoint = pt
        let vis = visibleRect

        // 구간(시작~끝)이 잡혀 있을 때 다른 곳을 누르면 구간을 푼다 → 모르고 ⌫ 눌러 그 구간이 지워지는 일 방지
        // (I만 찍은 상태는 그대로 두어 I → 이동 → O 흐름은 유지)
        if store.markRange != nil { store.clearMarks() }
        // 눈금자: 끌면 언제나 구간 선택, ⌥를 누른 채 끌면 재생헤드만 이동
        // (클릭하면 재생헤드가 그 자리로 오므로, 재생헤드 위를 누르면 이동으로 보던 예전 방식은 두 번째 끌기가 구간이 안 됐다)
        if pt.y - vis.minY < rulerH {
            store.player.pause()
            let tx = t(max(pt.x, vis.minX + headerW))
            drag = event.modifierFlags.contains(.option) ? .scrub : .range(from: snap(tx, excluding: nil))
            store.seek(tx)
            return
        }
        // 트랙 헤더
        if pt.x - vis.minX < headerW {
            if pt.y >= rulerH && pt.y < rulerH + captionH {
                store.updateProject(key: "showCaptions") { $0.showCaptions.toggle() }
            } else if let h = headerIconHit(pt) {
                store.toggleTrack(h.track, mute: h.mute)
            }
            return
        }
        // 자막 행
        if pt.y >= rulerH && pt.y < rulerH + captionH {
            if let (c, edge) = captionHit(pt) {
                store.selectCaption(c.id)
                drag = edge == 0 ? .captionMove(id: c.id, dt: 0) : .captionTrim(id: c.id, left: edge < 0, dt: 0)
                if event.clickCount == 2 { store.leftTab = .captions; store.seek(c.start) }
            } else {
                store.selectedCaption = nil
                store.seek(t(pt.x))
                drag = .range(from: snap(t(pt.x), excluding: nil))
            }
            return
        }
        // 클립
        if let hit = clipHit(pt) {
            store.selectedCaption = nil
            store.selectedBlur = nil
            let additive = !event.modifierFlags.intersection([.command, .shift]).isEmpty
            if event.modifierFlags.contains(.command), store.selection.contains(hit.clip.id) {
                store.selection.subtract(project.groupMembers(of: [hit.clip.id]))
                return
            } else if additive {
                store.selection.insert(hit.clip.id)
            } else if !store.selection.contains(hit.clip.id) {
                store.selection = [hit.clip.id]
            }
            // 그룹이면 동료 클립도 함께 선택
            store.selection = project.groupMembers(of: store.selection)
            if !additive && hit.edge != 0 && hit.clip.groupID == nil {
                store.selection = [hit.clip.id]
                drag = .trim(id: hit.clip.id, left: hit.edge < 0, dt: 0)
            } else {
                drag = .move(id: hit.clip.id, grabDT: t(pt.x) - hit.clip.start, origStart: hit.clip.start, origTrack: hit.track, dt: 0, dTrack: 0)
            }
            if event.clickCount == 2, hit.clip.kind == .media { store.seek(hit.clip.start) }
            needsDisplay = true
            return
        }
        // 빈 곳: 선택 해제 + 재생헤드 이동. 끌면 클립 여러 개 선택 (⇧/⌘ = 기존 선택에 더하기)
        // 시간 구간 선택은 눈금자를 끈다
        let additive = event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.command)
        marqueeBase = additive ? store.selection : []
        if !additive { store.selection = [] }
        store.selectedCaption = nil
        store.selectedBlur = nil
        store.seek(t(pt.x))
        drag = .marquee(from: pt, to: pt)
    }

    private func snap(_ time: Double, excluding id: UUID?) -> Double {
        guard store.snapping else { return time }
        var cands = [0, store.time]
        for c in project.tracks.flatMap(\.clips) where c.id != id && !store.selection.contains(c.id) { cands.append(c.start); cands.append(c.end) }
        if let a = store.markIn { cands.append(a) }
        if let b = store.markOut { cands.append(b) }
        let tol = Double(8 / zoom)
        if let best = cands.min(by: { abs($0 - time) < abs($1 - time) }), abs(best - time) < tol { return best }
        return time
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        autoscroll(with: event)
        guard let d = drag else { return }
        switch d {
        case .scrub:
            store.seek(t(max(pt.x, visibleRect.minX + headerW)))
        case .move(let id, let grab, let orig, let origTrack, _, _):
            guard let c = project.clip(id) else { return }
            lastPointerT = t(pt.x)
            freeMove = event.modifierFlags.contains(.option)
            var newStart = max(0, t(pt.x) - grab)
            // 시작/끝 모두 스냅 후보로
            let s1 = snap(newStart, excluding: id)
            if s1 != newStart { newStart = s1 } else {
                let e1 = snap(newStart + c.duration, excluding: id)
                if e1 != newStart + c.duration { newStart = e1 - c.duration }
            }
            let targetTrack = track(atY: pt.y) ?? origTrack
            let dTrack = max(0, min(project.tracks.count - 1, targetTrack)) - origTrack
            drag = .move(id: id, grabDT: grab, origStart: orig, origTrack: origTrack, dt: newStart - orig, dTrack: dTrack)
        case .trim(let id, let left, _):
            guard let c = project.clip(id) else { return }
            let tt = snap(t(pt.x), excluding: id)
            drag = .trim(id: id, left: left, dt: tt - (left ? c.start : c.end))
        case .captionMove(let id, _):
            guard let c = project.captions.first(where: { $0.id == id }) else { return }
            drag = .captionMove(id: id, dt: snap(t(pt.x) - t(mouseDownPoint.x) + c.start, excluding: nil) - c.start)
        case .captionTrim(let id, let left, _):
            guard let c = project.captions.first(where: { $0.id == id }) else { return }
            let tt = snap(t(pt.x), excluding: nil)
            drag = .captionTrim(id: id, left: left, dt: tt - (left ? c.start : c.end))
        case .range(let from):
            // 4px 이상 끌어야 구간으로 본다 (그냥 클릭은 재생헤드 이동만)
            guard abs(pt.x - mouseDownPoint.x) > 4 else { return }
            let to = snap(t(max(pt.x, visibleRect.minX + headerW)), excluding: nil)
            // 단순 클릭과 달리 범위 드래그는 이전 선택을 해제해 ⌫의 대상을 하나로 한정한다.
            if !store.selection.isEmpty || store.selectedCaption != nil || store.selectedBlur != nil {
                store.beginMarking()
            }
            store.markIn = min(from, to)
            store.markOut = max(from, to)
            store.seek(to)
        case .marquee(let from, _):
            drag = .marquee(from: from, to: pt)
            let r = NSRect(x: min(from.x, pt.x), y: min(from.y, pt.y), width: abs(from.x - pt.x), height: abs(from.y - pt.y))
            if r.width > 4 || r.height > 4 {
                var sel = marqueeBase
                for (ti, tr) in project.tracks.enumerated() {
                    for c in tr.clips {
                        let cr = NSRect(x: x(c.start), y: rowY(track: ti) + 3, width: CGFloat(c.duration) * zoom, height: trackH - 6)
                        if cr.intersects(r) { sel.insert(c.id) }
                    }
                }
                store.selection = project.groupMembers(of: sel)
            }
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { drag = nil; needsDisplay = true; window?.invalidateCursorRects(for: self) }
        guard let d = drag else { return }
        switch d {
        case .move(let id, _, _, let origTrack, let dt, let dTrack):
            guard abs(dt) > 0.0001 || dTrack != 0 else { return }
            // 기본 트랙: 끼워 넣어 순서 바꾸기 (⌥를 누르면 자유 이동)
            if reorderTarget() != nil {
                let pointer = lastPointerT
                store.apply { $0.reorder(clip: id, pointer: pointer) }
                store.showToast("순서를 바꿨습니다 (⌥를 누른 채 끌면 자유 이동)")
                return
            }
            let ids = store.selection.contains(id) ? store.selection : [id]
            store.apply { p in
                // 선택된 클립을 함께 이동
                let moving = ids.compactMap { cid -> (UUID, Int, Double)? in
                    guard let loc = p.locate(clip: cid) else { return nil }
                    return (cid, loc.track, p.tracks[loc.track].clips[loc.index].start)
                }.sorted { $0.2 < $1.2 }
                for (cid, ti, start) in moving {
                    let nt = max(0, min(p.tracks.count - 1, ti + dTrack))
                    p.move(clip: cid, toTrack: nt, start: start + dt)
                }
                _ = origTrack
            }
        case .trim(let id, let left, let dt):
            guard abs(dt) > 0.0001, let c = project.clip(id) else { return }
            let a = project.asset(c.assetID)
            let maxSrc: Double? = (c.kind == .media && a?.kind != .image) ? a?.duration : nil
            store.apply { p in
                if left { p.trimStart(clip: id, to: c.start + dt, maxSource: maxSrc) } else { p.trimEnd(clip: id, to: c.end + dt, maxSource: maxSrc) }
            }
        case .captionMove(let id, let dt):
            guard abs(dt) > 0.0001 else { return }
            store.updateCaption(id, key: "capmove") { c in
                let d = max(-c.start, dt)
                c.start += d; c.end += d
            }
        case .captionTrim(let id, let left, let dt):
            guard abs(dt) > 0.0001 else { return }
            store.updateCaption(id, key: "captrim") { c in
                if left { c.start = min(c.end - 0.1, max(0, c.start + dt)) } else { c.end = max(c.start + 0.1, c.end + dt) }
            }
        case .range:
            if let r = store.markRange {
                store.showToast("구간 \(TimeFormat.clock(r.lowerBound)) – \(TimeFormat.clock(r.upperBound)) · ⌫ 잘라내기 · 해제는 빈 곳 클릭, X, esc")
            }
        default:
            break
        }
    }

    override func scrollWheel(with event: NSEvent) {
        // ⌘/⌥ + 스크롤 = 확대/축소
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
            let f = 1 + event.scrollingDeltaY * 0.01
            store.zoom = min(800, max(0.5, store.zoom * Double(f)))
            return
        }
        super.scrollWheel(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let pt = convert(event.locationInWindow, from: nil)
        guard visibleEditingRect.contains(pt) else { return nil }
        let menu = NSMenu()
        if let hit = clipHit(pt) {
            if store.markRange != nil { store.clearMarks() }
            store.selectedCaption = nil
            store.selectedBlur = nil
            if !store.selection.contains(hit.clip.id) {
                store.selection = project.groupMembers(of: [hit.clip.id])
            }
            menu.addItem(MenuAction.item("재생헤드에서 분할  (⌘T / S)") { [weak store] in store?.splitAtPlayhead() })
            menu.addItem(MenuAction.item("복제  (⌘D)") { [weak store] in store?.duplicateSelection() })
            menu.addItem(MenuAction.item("복사  (⌘C)") { [weak store] in store?.copySelection() })
            menu.addItem(.separator())
            if store.selection.count >= 2 {
                menu.addItem(MenuAction.item("그룹으로 묶기  (⌘G)") { [weak store] in store?.groupSelection() })
                menu.addItem(MenuAction.item("하나로 합치기  (⌘J)") { [weak store] in store?.joinSelection() })
            }
            if hit.clip.groupID != nil {
                menu.addItem(MenuAction.item("그룹 해제  (⇧⌘G)") { [weak store] in store?.ungroupSelection() })
            }
            menu.addItem(.separator())
            let speed = NSMenuItem(title: L("속도"), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for s in [0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4, 8, 12, 16, 20] {
                let it = MenuAction.item(Self.speedLabel(s)) { [weak store] in store?.setSpeed(s) }
                if abs(hit.clip.speed - s) < 0.001 { it.state = .on }
                sub.addItem(it)
            }
            speed.submenu = sub
            if hit.clip.kind == .media, project.asset(hit.clip.assetID)?.kind != .image { menu.addItem(speed) }
            if let a = project.asset(hit.clip.assetID), a.hasAudio {
                menu.addItem(MenuAction.item(a.words == nil ? "음성 인식 (STT)" : "음성 다시 인식") { [weak store] in store?.transcribe(a.id) })
            }
            menu.addItem(.separator())
            menu.addItem(MenuAction.item("삭제  (⌫)") { [weak store] in store?.deleteSelection(ripple: false) })
            menu.addItem(MenuAction.item("삭제 후 빈틈 메우기  (⌘⌫)") { [weak store] in store?.deleteSelection(ripple: true) })
        } else if let (c, _) = captionHit(pt) {
            store.selectCaption(c.id)
            menu.addItem(MenuAction.item("자막 편집") { [weak store] in store?.leftTab = .captions })
            menu.addItem(MenuAction.item("자막과 영상 함께 삭제") { [weak store] in store?.deleteCaptions([c.id], withVideo: true) })
            menu.addItem(MenuAction.item("자막만 삭제 (영상 유지)") { [weak store] in store?.deleteCaptions([c.id], withVideo: false) })
        } else {
            let tt = t(pt.x)
            menu.addItem(MenuAction.item("여기에 텍스트 추가") { [weak store] in store?.seek(tt); store?.addTextClip() })
            menu.addItem(MenuAction.item("여기에 자막 추가") { [weak store] in store?.seek(tt); store?.addCaption() })
            menu.addItem(MenuAction.item("모든 트랙 분할  (⇧⌘T)") { [weak store] in store?.splitAtPlayhead(all: true) })
            menu.addItem(.separator())
            menu.addItem(MenuAction.item("트랙 추가") { [weak store] in store?.addTrack() })
            menu.addItem(MenuAction.item("빈 트랙 정리") { [weak store] in store?.removeEmptyTracks() })
        }
        return menu
    }

    // MARK: 끌어다 놓기

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let pt = convert(sender.draggingLocation, from: nil)
        let ti = max(0, min(project.tracks.count - 1, track(atY: pt.y) ?? 0))
        dropIndicator = (ti, snap(t(pt.x), excluding: nil))
        needsDisplay = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropIndicator = nil
        needsDisplay = true
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let d = dropIndicator else { return false }
        dropIndicator = nil
        needsDisplay = true
        let pb = sender.draggingPasteboard
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            store.importFiles(urls, place: (d.track, d.time))
            return true
        }
        if let s = pb.string(forType: .string), let id = UUID(uuidString: s) {
            store.addToTimeline(id, track: d.track, at: d.time)
            return true
        }
        return false
    }
}

/// 클로저 기반 메뉴 항목
final class MenuAction: NSObject {
    let action: () -> Void
    init(_ a: @escaping () -> Void) { action = a }
    @objc func run() { action() }

    static func item(_ title: String, _ a: @escaping () -> Void) -> NSMenuItem {
        let target = MenuAction(a)
        let it = NSMenuItem(title: L(title), action: #selector(run), keyEquivalent: "")
        it.target = target
        it.representedObject = target // 유지
        return it
    }
}

extension NSImage {
    func tinted(_ color: NSColor) -> NSImage {
        let img = self.copy() as! NSImage
        img.lockFocus()
        color.set()
        NSRect(origin: .zero, size: img.size).fill(using: .sourceAtop)
        img.unlockFocus()
        img.isTemplate = false
        return img
    }
}
