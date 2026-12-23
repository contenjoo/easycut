import AVFoundation
import VideoToolbox
import AppKit
import SwiftUI

/// `EasyCut --selftest [작업폴더]` : 화면 없이 편집 엔진 전체를 검사한다.
enum SelfTest {
    static var failures = 0

    static func check(_ cond: Bool, _ msg: String) {
        print(cond ? "  ✅ \(msg)" : "  ❌ \(msg)")
        if !cond { failures += 1 }
    }

    static func run() {
        let args = CommandLine.arguments
        let dir: URL
        if let i = args.firstIndex(of: "--selftest"), i + 1 < args.count {
            dir = URL(fileURLWithPath: args[i + 1])
        } else {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("easycut-selftest")
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        isolateFromRealApp(dir)
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do { try await runAsync(dir) } catch {
                print("❌ 오류: \(error)")
                failures += 1
            }
            sem.signal()
        }
        while sem.wait(timeout: .now() + 0.05) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        print(failures == 0 ? "\n모든 검사 통과" : "\n실패 \(failures)건")
        exit(failures == 0 ? 0 : 1)
    }

    /// 셀프테스트 격리, 자동 저장 전 백업
    /// 녹화 구간 쓰기: 정지하면 한 파일로 잇고, 강제 종료로 남은 구간은 다음 실행에서 복구한다
    static func testRecordingSegments(_ dir: URL) async {
        print("▶ 녹화 구간 쓰기·복구")
        let root = dir.appendingPathComponent("segments", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tracks = [
            SegmentedWriter.Track(mediaType: .video, settings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240,
                                                                AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]]),
            SegmentedWriter.Track(mediaType: .audio, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000]),
        ]
        guard let pixel = makeGrayPixelBuffer(320, 240, 200) else { check(false, "테스트 프레임 만들기"); return }
        let q = DispatchQueue(label: "selftest.segments")

        /// 0초부터 `until`초까지 30fps 영상(gap 동안은 화면이 그대로라 프레임 없음)과 21ms 단위 소리를 넣는다
        func feed(_ w: SegmentedWriter, until: Double, gap: ClosedRange<Double>?) {
            var vt = 0.0, at = 0.0
            while vt < until || at < until {
                if at <= vt {
                    if let sb = makeToneBuffer(at: at) { appendRetrying(w, sb, 1) }
                    at += 1024.0 / 48000
                } else {
                    if gap?.contains(vt) != true, let sb = makeVideoBuffer(pixel, at: vt) { appendRetrying(w, sb, 0) }
                    vt += 1.0 / 30
                }
                q.sync { w.tick(now: CMTime(seconds: min(vt, at), preferredTimescale: 600)) }
            }
        }
        func appendRetrying(_ w: SegmentedWriter, _ sb: CMSampleBuffer, _ track: Int) {
            for _ in 0..<200 {
                if q.sync(execute: { w.append(sb, track: track) }) != .dropped { return }
                usleep(2000)
            }
        }

        // 1) 정상 정지: 1초 구간 4개를 한 파일로 잇는다. 1.2~2.6초는 화면이 그대로(프레임 없음)
        let final = root.appendingPathComponent("녹화 화면.mp4")
        do {
            let w = try SegmentedWriter(finalURL: final, fileType: .mp4, tracks: tracks, origin: .zero, length: 1)
            feed(w, until: 3.5, gap: 1.2...2.6)
            q.sync { w.close(at: CMTime(seconds: 3.5, preferredTimescale: 600)) }
            let url = try await w.finish()
            let asset = AVURLAsset(url: url)
            let d = (try? await asset.load(.duration).seconds) ?? 0
            check(abs(d - 3.5) < 0.1, "구간 4개를 이은 길이 3.5초: \(d)")
            let v = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            let a = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            check(v.count == 1 && a.count == 1, "이은 파일의 영상·소리 트랙 하나씩: \(v.count)·\(a.count)")
            if let vt = v.first {
                let fds = (try? await vt.load(.formatDescriptions)) ?? []
                check(fds.count == 1, "이은 영상 형식 정보 하나 (FFmpeg 호환): \(fds.count)")
                // 구간마다 편집 목록이 생기면 FFmpeg가 프레임 시각을 잘못 읽는다
                let segs = (try? await vt.load(.segments)) ?? []
                check(segs.count <= 2, "이은 영상 편집 목록이 구간마다 생기지 않음 (FFmpeg 호환): \(segs.count)")
            }
            if let at = a.first, let r = try? await at.load(.timeRange) {
                check(abs(r.duration.seconds - 3.5) < 0.1, "이은 소리 길이 3.5초 (구간 이음매 빈틈 없음): \(r.duration.seconds)")
            }
            // 화면이 그대로인 동안 시작한 2초 구간도 직전 프레임으로 채워져야 한다 (검은 화면 아님)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            if let img = try? await gen.image(at: CMTime(seconds: 2.3, preferredTimescale: 600)).image {
                let lum = averageLuma(img)
                check(lum > 150, "화면이 멈춘 동안 새 구간도 직전 화면 유지 (밝기 \(Int(lum)))")
            } else {
                check(false, "2.3초 프레임 읽기")
            }
            check(!FileManager.default.fileExists(atPath: SegmentedWriter.partsDir(for: final).path), "잇고 나면 구간 폴더 정리")
        } catch {
            check(false, "구간 녹화 정지: \(error.localizedDescription)")
        }

        // 1-1) 구간 하나로 끝난 짧은 녹화: 0.3초 뒤로 화면이 그대로여도 영상 트랙이 끝까지 이어져야 한다
        let short = root.appendingPathComponent("짧은 녹화 화면.mp4")
        do {
            let w = try SegmentedWriter(finalURL: short, fileType: .mp4, tracks: tracks, origin: .zero, length: 30)
            feed(w, until: 2.0, gap: 0.3...2.0)
            q.sync { w.close(at: CMTime(seconds: 2.0, preferredTimescale: 600)) }
            let asset = AVURLAsset(url: try await w.finish())
            if let vt = try? await asset.loadTracks(withMediaType: .video).first, let r = try? await vt.load(.timeRange) {
                check(abs(r.end.seconds - 2.0) < 0.1, "구간 하나짜리 녹화도 멈춘 화면이 끝까지 이어짐: \(r.end.seconds)")
            } else {
                check(false, "짧은 녹화 영상 트랙 읽기")
            }
            let gen = AVAssetImageGenerator(asset: asset)
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            let img = try? await gen.image(at: CMTime(seconds: 1.8, preferredTimescale: 600)).image
            check(img.map { averageLuma($0) > 150 } == true, "짧은 녹화 1.8초에도 마지막 화면 표시")
        } catch {
            check(false, "짧은 녹화 정지: \(error.localizedDescription)")
        }

        // 1-2) 한 구간만 다른 인코더(소프트웨어)로 저장돼도 형식 정보 하나로 이어져야 한다
        for (w, h, extra) in [(320, 240, [:] as [String: Any]),
                              (1920, 1080, [AVVideoAverageBitRateKey: 12_000_000, AVVideoExpectedSourceFrameRateKey: 60,
                                            AVVideoMaxKeyFrameIntervalKey: 120, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel])] {
            for software in [[1], [1, 2]] { await testMixedEncoderParts(root, w, h, extra, tagged: w == 1920, software: software) }
        }

        // 2) 강제 종료: 마감된 구간(0~2초)만 남고, 쓰던 구간은 망가진 채 남는다
        let crashed = root.appendingPathComponent("녹화 카메라.mp4")
        do {
            let w = try SegmentedWriter(finalURL: crashed, fileType: .mp4, tracks: tracks, origin: .zero, length: 1)
            check(SegmentedWriter.leftovers(in: root).isEmpty, "녹화 중인 구간 폴더는 복구 대상 아님")
            feed(w, until: 2.5, gap: nil)
            q.sync { w.tick(now: CMTime(seconds: 4.6, preferredTimescale: 600)) }
            try? await Task.sleep(nanoseconds: 1_500_000_000)   // 마감 중인 구간 쓰기가 끝나길 기다림
            q.sync { w.cancelOpen() }   // 강제 종료처럼 잠금이 풀린다
            try? Data(repeating: 7, count: 4096).write(to: SegmentedWriter.partsDir(for: crashed).appendingPathComponent("part-00004.mp4"))
            let left = SegmentedWriter.leftovers(in: root)
            check(left.count == 1, "강제 종료로 남은 구간 폴더 찾음: \(left.count)")
            if let d = left.first, let url = try await SegmentedWriter.recover(d) {
                let dur = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
                check(url.lastPathComponent == crashed.lastPathComponent && abs(dur - 2.0) < 0.15,
                      "망가진 구간은 건너뛰고 마감된 2초 복구: \(url.lastPathComponent) \(dur)")
                check(!FileManager.default.fileExists(atPath: d.path), "복구하고 나면 구간 폴더 정리")
            } else {
                check(false, "강제 종료 녹화 복구")
            }
            // 같은 이름이 이미 있으면 덮어쓰지 않고 "(복구)" 이름으로 만든다
            let w2 = try SegmentedWriter(finalURL: crashed, fileType: .mp4, tracks: tracks, origin: .zero, length: 1)
            feed(w2, until: 1.2, gap: nil)
            q.sync { w2.tick(now: CMTime(seconds: 3.1, preferredTimescale: 600)) }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            q.sync { w2.cancelOpen() }
            if let d = SegmentedWriter.leftovers(in: root).first, let url = try await SegmentedWriter.recover(d) {
                check(url.lastPathComponent == "녹화 카메라 (복구).mp4", "기존 파일 보존, 복구본 새 이름: \(url.lastPathComponent)")
            } else {
                check(false, "같은 이름 복구")
            }
        } catch {
            check(false, "강제 종료 복구: \(error.localizedDescription)")
        }
    }

    /// 구간 3개 중 `software`번째를 소프트웨어 인코더 구간으로 바꿔 잇는다 (적은 쪽·많은 쪽 모두). 구간마다 밝기가 다르다.
    static func testMixedEncoderParts(_ root: URL, _ w: Int, _ h: Int, _ extra: [String: Any], tagged: Bool, software: [Int]) async {
        let label = "\(w)×\(h) 소프트웨어 \(software.count)/3"
        let luma: [UInt8] = [60, 200, 120]
        func parts(_ name: String, useSoftware: Bool) async throws -> URL {
            var settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
                AVVideoCompressionPropertiesKey: extra.merging([AVVideoAllowFrameReorderingKey: false]) { $1 },
            ]
            if useSoftware { settings[AVVideoEncoderSpecificationKey] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: false] }
            let url = root.appendingPathComponent(name)
            let sw = try SegmentedWriter(finalURL: url, fileType: .mp4, tracks: [.init(mediaType: .video, settings: settings)], origin: .zero, length: 1)
            let q = DispatchQueue(label: "selftest.mixed")
            for i in 0..<90 {
                guard let pb = makeGrayPixelBuffer(w, h, luma[i / 30]) else { continue }
                if tagged {   // 화면 녹화 프레임처럼 색 정보를 붙인다
                    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
                    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
                    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
                }
                guard let sb = makeVideoBuffer(pb, at: Double(i) / 30) else { continue }
                for _ in 0..<500 {
                    if q.sync(execute: { sw.append(sb, track: 0) }) != .dropped { break }
                    usleep(2000)
                }
            }
            q.sync { sw.tick(now: CMTime(seconds: 5.1, preferredTimescale: 600)) }
            try? await Task.sleep(nanoseconds: 1_000_000_000)   // 마감 중인 구간 쓰기가 끝나길 기다림
            q.sync { sw.cancelOpen() }
            return SegmentedWriter.partsDir(for: url)
        }
        func avcC(_ url: URL) async -> [Data] {
            guard let t = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
                  let fds = try? await t.load(.formatDescriptions) else { return [] }
            return fds.compactMap {
                (CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any])?["avcC"] as? Data
            }
        }
        do {
            let main = try await parts("섞인 인코더 \(w)-\(software.count).mp4", useSoftware: false)
            let other = try await parts("소프트웨어 \(w)-\(software.count).mp4", useSoftware: true)
            let odd = main.appendingPathComponent("part-00001.mp4")
            for k in software {
                let name = "part-0000\(k).mp4"
                try FileManager.default.removeItem(at: main.appendingPathComponent(name))
                try FileManager.default.copyItem(at: other.appendingPathComponent(name), to: main.appendingPathComponent(name))
            }
            try? FileManager.default.removeItem(at: other)
            let first = await avcC(main.appendingPathComponent("part-00000.mp4")), mixed = await avcC(odd)
            guard first != mixed else {
                print("  (이 Mac에서는 두 인코더 설정이 같아 섞인 구간 검사를 건너뜀)")
                try? FileManager.default.removeItem(at: main)
                return
            }
            guard let url = try await SegmentedWriter.recover(main) else { check(false, "섞인 인코더 구간 잇기 \(label)"); return }
            let joined = await avcC(url)
            check(joined.count == 1, "인코더가 섞인 구간도 형식 정보 하나 \(label): \(joined.count)")
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            var seen: [Double] = []
            for t in [0.5, 1.5, 2.5] {
                if let img = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image { seen.append(averageLuma(img)) }
            }
            check(seen.count == 3 && zip(seen, luma).allSatisfy { abs($0 - Double($1)) < 12 },
                  "섞인 구간의 화면 순서·밝기 유지 \(label): \(seen.map { Int($0) })")
            let d = (try? await asset.load(.duration).seconds) ?? 0
            check(abs(d - 3) < 0.1, "섞인 구간을 이은 길이 3초 \(label): \(d)")
        } catch {
            check(false, "섞인 인코더 구간 \(label): \(error.localizedDescription)")
        }
    }

    static func makeGrayPixelBuffer(_ w: Int, _ h: Int, _ value: UInt8) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        memset(CVPixelBufferGetBaseAddress(pb), Int32(value), CVPixelBufferGetDataSize(pb))
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    static func makeVideoBuffer(_ pb: CVPixelBuffer, at t: Double) -> CMSampleBuffer? {
        var fd: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fd)
        guard let fd else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: CMTime(seconds: t, preferredTimescale: 48000), decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fd, sampleTiming: &timing, sampleBufferOut: &sb)
        return sb
    }

    /// 440Hz 16비트 모노 PCM 1024샘플
    static func makeToneBuffer(at t: Double) -> CMSampleBuffer? {
        let n = 1024
        var asbd = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                               mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var fd: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
        guard let fd else { return nil }
        let start = Int((t * 48000).rounded())
        var samples = (0..<n).map { i in Int16(sin(Double(start + i) * 2 * .pi * 440 / 48000) * 8000) }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n * 2, blockAllocator: nil, customBlockSource: nil,
                                           offsetToData: 0, dataLength: n * 2, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block else { return nil }
        CMBlockBufferReplaceDataBytes(with: &samples, blockBuffer: block, offsetIntoDestination: 0, dataLength: n * 2)
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: fd, sampleCount: n,
                                                             presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: 48000),
                                                             packetDescriptions: nil, sampleBufferOut: &sb)
        return sb
    }

    static func averageLuma(_ img: CGImage) -> Double {
        let w = 16, h = 16
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0
        for i in stride(from: 0, to: px.count, by: 4) { sum += Double(px[i]) * 0.299 + Double(px[i + 1]) * 0.587 + Double(px[i + 2]) * 0.114 }
        return sum / Double(w * h)
    }

    @MainActor
    static func testDataSafety(_ dir: URL) async {
        print("▶ 데이터 보호")
        check(AppPaths.support.path.hasPrefix(dir.path), "셀프테스트 지원 폴더가 작업 폴더 안: \(AppPaths.support.path)")
        check(EditorStore.recoveryURL.path.hasPrefix(dir.path), "셀프테스트 복구 파일이 실제 앱과 분리됨")
        check(UserDefaults.standard.object(forKey: "autosave") as? Bool == false, "셀프테스트 중 자동 저장 꺼짐")
        let url = dir.appendingPathComponent("백업 검사.easycut")
        let bak = EditorStore.autosaveBackupURL(for: url)
        try? FileManager.default.removeItem(at: bak)
        try? Data("원본".utf8).write(to: url)
        let store = EditorStore()
        check(store.backupBeforeFirstAutosave(url), "자동 저장 전 백업 성공")
        check((try? String(contentsOf: bak, encoding: .utf8)) == "원본", "백업에 원본 내용 보존: \(bak.lastPathComponent)")
        try? Data("자동 저장 1".utf8).write(to: url)
        store.backupBeforeFirstAutosave(url)
        check((try? String(contentsOf: bak, encoding: .utf8)) == "원본", "같은 실행에서 두 번째 자동 저장은 백업을 덮어쓰지 않음")
        print("▶ 말소리 판별")
        let tone = [Float](repeating: 0.2, count: 200)
        check(!SpeechCheck.judge(frameRMS: tone).likelySpeech, "일정한 시험음은 말소리 아님")
        check(!SpeechCheck.judge(frameRMS: [Float](repeating: 0, count: 200)).likelySpeech, "무음은 말소리 아님")
        let talk = (0..<200).map { i -> Float in i % 7 == 0 ? 0.002 : [0.02, 0.15, 0.06, 0.3, 0.01][i % 5] }
        check(SpeechCheck.judge(frameRMS: talk).likelySpeech, "크기가 오르내리는 소리는 말소리")
        let drift = (0..<600).map { i in Float(0.004 + 0.01 * Double(i) / 600) }
        check(!SpeechCheck.judge(frameRMS: drift).likelySpeech, "크기가 서서히 바뀌는 소리는 말소리 아님")
        let repeated = Array(repeating: ["이", "녀석이", "너무", "잘", "안", "돼"], count: 4).flatMap { $0 }
        check(SpeechCheck.looksRepetitive(repeated), "같은 문장 반복은 의심스러운 인식")
        check(!SpeechCheck.looksRepetitive("안녕하세요 오늘은 방송 스튜디오 녹화를 확인합니다 화면과 카메라가 잘 나오는지 봅시다 그리고 끝".split(separator: " ").map(String.init)),
              "보통 문장은 반복 아님")
        testRecoveryPerInstance()
        testEditorState(dir)
        testExternalChange(dir)
        check(AITools.reviewExportDirectory.path.hasPrefix(dir.path), "구간 확인 영상이 ~/Movies 대신 작업 폴더로: \(AITools.reviewExportDirectory.path)")
        let notes = Updater.plainNotes("## 새 기능\n**빨라짐** [내려받기](https://example.com/a.dmg) ![그림](a.png) [빈]()")
        check(notes == "새 기능\n빨라짐 내려받기 그림 빈", "업데이트 안내에서 마크다운 링크는 글만 남김: \(notes)")
    }

    @MainActor
    private static func testEditorState(_ dir: URL) {
        print("▶ 프로젝트 전환과 선택 보호")
        let store = EditorStore()
        let own = EditorStore.recoveryURL
        let unique = dir.appendingPathComponent(UUID().uuidString)
        let file = unique.appendingPathExtension("easycut")
        let broken = unique.appendingPathExtension("invalid.easycut")
        defer {
            store.clearRecovery()
            for url in [file, broken] { try? FileManager.default.removeItem(at: url) }
        }
        store.addCaption()
        let caption = store.selectedCaption
        let captionsOnly = store.project
        store.cutSelection()
        check(store.project == captionsOnly, "클립 없이 ⌘X를 눌러도 자막 유지")
        var prompts = 0
        store.discardResponder = { prompts += 1; return .alertThirdButtonReturn }
        store.newProject()
        check(prompts == 1 && store.project == captionsOnly && store.dirty, "자막 전용 작업을 닫을 때 저장 확인과 취소")
        check(store.preserveForUpdate(), "새 프로젝트 업데이트 전 자막 복구 파일 작성")
        let recovered = (try? Data(contentsOf: own)).flatMap { try? JSONDecoder().decode(Project.self, from: $0) }
        check(recovered == captionsOnly, "미디어 없는 자막 작업 복구 내용 일치")
        try? Data("invalid".utf8).write(to: broken)
        let opened = store.open(broken)
        check(!opened && prompts == 1 && store.alert != nil && store.project == captionsOnly && FileManager.default.fileExists(atPath: own.path),
              "손상된 파일 열기 실패 시 기존 작업과 복구 파일 보존")
        store.alert = nil
        try? JSONEncoder().encode(Project()).write(to: file)
        check(!store.open(file) && prompts == 2 && store.project == captionsOnly && store.dirty,
              "프로젝트 열기 취소 시 함께 가져오던 파일도 중단")
        store.setMarkIn()
        store.deleteSelection(ripple: false)
        check(store.selectedCaption == nil && store.project == captionsOnly, "시작점만 지정한 상태에서 이전 자막 삭제 방지")
        store.selectCaption(caption)
        check(store.markIn == 0, "자막으로 이동해도 설정 중인 시작점 유지")
        store.markOut = 1
        store.addTextClip()
        check(store.selection.count == 1 && store.selectedCaption == nil && store.markRange == nil,
              "텍스트 추가 후 이전 자막과 완성된 구간 선택 해제")
        store.copySelection()
        store.setMarkOut()
        store.markIn = 0
        store.markOut = 1
        let withText = store.project
        store.cutSelection()
        check(store.project == withText, "구간만 있을 때 ⌘X로 영상 삭제 방지")
        store.projectURL = file
        check(!store.preserveForUpdate() && store.dirty, "자동 저장이 꺼진 기존 파일에 변경이 남으면 업데이트 중단")
        check(store.save() && store.preserveForUpdate(), "저장한 프로젝트는 업데이트 허용")
        store.selectedBlur = UUID()
        store.drawingBlur = true
        store.newProject()
        store.paste()
        check(!store.drawingBlur && store.selectedBlur == nil && store.markRange == nil && store.project.duration == 0 && !store.dirty,
              "새 프로젝트에 이전 구간·가리기·클립이 남지 않음")
        store.markIn = 0
        store.markOut = 1
        store.selectedCaption = UUID()
        store.open(file)
        store.deleteSelection(ripple: false)
        check(store.project == withText && !store.canUndo && store.markRange == nil && store.selectedCaption == nil,
              "다시 연 프로젝트에서 이전 구간이 삭제되지 않음")
        let missing = MediaAsset(path: dir.appendingPathComponent("없는영상.mp4").path, name: "누락", kind: .video,
                                 duration: 4, width: 640, height: 360, hasAudio: false)
        store.apply { $0.assets = [missing] }
        store.addToTimeline(missing.id)
        check(store.alert != nil && store.project.tracks == withText.tracks, "누락 파일 삽입 시 빈 클립 생성 방지")
        store.discardResponder = { .alertSecondButtonReturn }
        store.newProject()
        store.addTextClip()
        store.autosaveNow()
        let textOnly = (try? Data(contentsOf: own)).flatMap { try? JSONDecoder().decode(Project.self, from: $0) }
        check(textOnly == store.project && store.project.assets.isEmpty, "텍스트 클립 전용 프로젝트 복구 파일 작성")
        store.newProject()
    }

    private static func fileDate(_ url: URL, _ d: Date) {
        try? FileManager.default.setAttributes([.modificationDate: d], ofItemAtPath: url.path)
    }

    private static func projectData(width: Double) -> Data {
        var p = Project()
        p.assets = [MediaAsset(path: "/tmp/x.mp4", name: "x", kind: .video, duration: 10, width: 1920, height: 1080, hasAudio: true)]
        p.canvasWidth = width
        return (try? JSONEncoder().encode(p)) ?? Data()
    }

    /// 1·3: 실행마다 다른 복구 파일, 자동 저장을 꺼도 복구 파일 보관, 끝난 실행의 파일만 복구 제안
    @MainActor
    static func testRecoveryPerInstance() {
        let fm = FileManager.default
        let rdir = RecoveryFiles.directory
        let own = EditorStore.recoveryURL
        check(own.deletingLastPathComponent().standardizedFileURL.path == rdir.standardizedFileURL.path
              && own.lastPathComponent.contains(RecoveryFiles.instanceID), "복구 파일이 실행마다 따로: \(own.lastPathComponent)")
        let ma = MediaAsset(path: "/tmp/x.mp4", name: "x", kind: .video, duration: 10, width: 1920, height: 1080, hasAudio: true)
        let s1 = EditorStore()
        s1.clearRecovery()
        s1.apply { $0.assets = [ma] }
        s1.autosaveNow()
        check(!s1.autosaveEnabled && fm.fileExists(atPath: own.path), "자동 저장을 꺼도 저장 안 한 새 프로젝트는 복구 파일에 보관")
        s1.clearRecovery()
        s1.saveRecoveryNow()
        check(fm.fileExists(atPath: own.path), "업데이트 전 보관도 이 실행의 복구 파일에")

        // 실행 중인 다른 EasyCut(잠금을 쥔 파일), 강제 종료된 실행(잠금이 풀린 파일), 예전 버전의 단일 파일
        let alive = rdir.appendingPathComponent("복구용 프로젝트 1-ALIVE.easycut")
        let dead = rdir.appendingPathComponent("복구용 프로젝트 2-DEAD.easycut")
        let legacy = RecoveryFiles.legacyURL
        let staleLock = rdir.appendingPathComponent("복구용 프로젝트 3-GONE.lock")
        try? projectData(width: 1001).write(to: alive)
        try? projectData(width: 1002).write(to: dead)
        try? projectData(width: 1003).write(to: legacy)
        fm.createFile(atPath: RecoveryFiles.lockURL(for: dead).path, contents: nil)
        fm.createFile(atPath: staleLock.path, contents: nil)
        let aliveLock = Darwin.open(RecoveryFiles.lockURL(for: alive).path, O_RDWR | O_CREAT, 0o644)
        check(aliveLock >= 0 && flock(aliveLock, LOCK_EX | LOCK_NB) == 0, "다른 실행 흉내: 잠금 쥠")
        defer { close(aliveLock) }
        fileDate(alive, Date())
        fileDate(dead, Date().addingTimeInterval(-60))
        fileDate(legacy, Date().addingTimeInterval(-3600))
        fileDate(own, Date().addingTimeInterval(30))
        let left = RecoveryFiles.leftovers().map(\.lastPathComponent)
        check(left == [dead.lastPathComponent, legacy.lastPathComponent], "실행 중인 EasyCut의 복구 파일은 빼고 최근 순: \(left)")
        s1.clearRecovery()
        check(!fm.fileExists(atPath: own.path) && fm.fileExists(atPath: alive.path) && fm.fileExists(atPath: dead.path) && fm.fileExists(atPath: legacy.path),
              "복구 파일 지우기는 이 실행의 파일만")

        var offered: [String] = []
        let s2 = EditorStore()
        s2.recoveryResponder = { u, _ in offered.append(u.lastPathComponent); return true }
        s2.offerRecovery()
        check(offered == [dead.lastPathComponent], "끝난 실행의 가장 최근 작업 하나만 물음: \(offered)")
        check(s2.project.canvasWidth == 1002 && s2.dirty && s2.projectURL == nil, "복구한 작업이 열림 (편집됨)")
        check(!fm.fileExists(atPath: dead.path) && fm.fileExists(atPath: own.path), "복구한 작업은 이 실행의 복구 파일로 옮겨 담음")
        check(fm.fileExists(atPath: alive.path) && fm.fileExists(atPath: legacy.path), "나머지 복구 파일은 다음 실행까지 남김")
        check(!fm.fileExists(atPath: staleLock.path) && !fm.fileExists(atPath: RecoveryFiles.lockURL(for: dead).path), "끝난 실행의 잠금 파일 정리")

        offered = []
        let s3 = EditorStore()
        s3.recoveryResponder = { u, _ in offered.append(u.lastPathComponent); return false }
        s3.offerRecovery()
        check(offered == [legacy.lastPathComponent], "예전 버전의 단일 복구 파일도 읽음: \(offered)")
        check(!fm.fileExists(atPath: legacy.path) && fm.fileExists(atPath: alive.path) && fm.fileExists(atPath: own.path), "버리기는 고른 파일만 지움")

        try? fm.removeItem(at: alive)
        try? fm.removeItem(at: RecoveryFiles.lockURL(for: alive))
        s3.clearRecovery()
    }

    /// 2: 다른 창·다른 Mac이 저장한 프로젝트 파일을 자동 저장이 덮어쓰지 않는다
    @MainActor
    static func testExternalChange(_ dir: URL) {
        let defaults = UserDefaults.standard
        let oldArgs = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var args = oldArgs
        args["autosave"] = true
        defaults.setVolatileDomain(args, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(oldArgs, forName: UserDefaults.argumentDomain) }

        let fm = FileManager.default
        let url = dir.appendingPathComponent("동시 편집.easycut")
        let other = EditorStore.externalVersionURL(for: url)
        for u in [url, other, EditorStore.autosaveBackupURL(for: url)] { try? fm.removeItem(at: u) }
        func width() -> Double? {
            (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Project.self, from: $0) }?.canvasWidth
        }
        let ma = MediaAsset(path: "/tmp/x.mp4", name: "x", kind: .video, duration: 10, width: 1920, height: 1080, hasAudio: true)
        let a = EditorStore()
        var prompts = 0
        a.externalChangeResponder = { _ in prompts += 1; return .cancel }
        a.apply { $0.assets = [ma]; $0.canvasWidth = 1100 }
        a.projectURL = url
        check(a.save() && width() == 1100, "창 A가 저장")
        let b = EditorStore()
        b.open(url)
        b.apply { $0.canvasWidth = 1200 }
        usleep(20_000)
        b.autosaveNow()
        check(width() == 1200 && !b.dirty, "창 B 자동 저장 (바뀐 것 없으면 묻지 않음)")
        a.apply { $0.canvasWidth = 1300 }
        a.autosaveNow()
        check(width() == 1200 && a.externalChangePending && a.dirty, "창 A 자동 저장은 B가 저장한 파일을 덮어쓰지 않고 멈춤")
        a.apply { $0.canvasWidth = 1310 }
        a.autosaveNow()
        check(width() == 1200, "멈춘 동안 자동 저장 안 함")
        check(!a.save() && width() == 1200 && prompts == 1, "⌘S는 물어본 뒤 취소하면 저장 안 함")
        a.externalChangeResponder = { _ in prompts += 1; return .overwrite }
        check(a.save() && width() == 1310 && !a.externalChangePending, "덮어쓰기를 고르면 저장")
        let kept = (try? Data(contentsOf: other)).flatMap { try? JSONDecoder().decode(Project.self, from: $0) }?.canvasWidth
        check(kept == 1200, "덮어쓴 다른 곳의 내용은 .other.bak으로 남김")
        a.apply { $0.canvasWidth = 1320 }
        usleep(20_000)
        a.autosaveNow()
        check(width() == 1320 && prompts == 2, "다시 자동 저장은 묻지 않고 계속")
        b.externalChangeResponder = { _ in .reopen }
        b.apply { $0.canvasWidth = 1400 }
        check(!b.save() && b.project.canvasWidth == 1320 && !b.dirty && width() == 1320, "다시 열기를 고르면 디스크 내용으로")
        for u in [url, other, EditorStore.autosaveBackupURL(for: url)] { try? fm.removeItem(at: u) }
    }

    /// 실제 앱의 복구 파일·자동 저장을 건드리지 않도록 이 프로세스만 따로 쓴다.
    /// 지원 폴더는 작업 폴더 아래로 옮기고(모델은 실제 폴더를 읽기만 함), 자동 저장은 끈다.
    static func isolateFromRealApp(_ dir: URL) {
        if (ProcessInfo.processInfo.environment["EASYCUT_SUPPORT_DIR"] ?? "").isEmpty {
            setenv("EASYCUT_SUPPORT_DIR", dir.appendingPathComponent("support", isDirectory: true).path, 1)
            AppPaths.useRealModels = true
        }
        if (ProcessInfo.processInfo.environment["EASYCUT_REVIEW_EXPORT_DIR"] ?? "").isEmpty {
            setenv("EASYCUT_REVIEW_EXPORT_DIR", dir.appendingPathComponent("review-exports", isDirectory: true).path, 1)
        }
        let defaults = UserDefaults.standard
        var domain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        domain["autosave"] = false
        defaults.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
    }

    /// `--audio-probe 파일 시간` : 앱과 같은 재생 경로로 해당 파일 소리 측정
    static func audioProbe(_ url: URL, at t: Double) {
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let a = try await MediaProbe.probe(url)
                var p = Project()
                p.assets = [a]
                p.insert(asset: a, track: 0, at: 0)
                let built = try await CompositionBuilder.build(project: p, renderSize: CompositionBuilder.previewSize(for: p))
                print("오디오 트랙 수(합성):", built.composition.tracks(withMediaType: .audio).count, "믹스 입력:", built.audioMix.inputParameters.count)
                for sp: Float in [1, 2] {
                    let peak = try await AudioProbe.measure(built: built, rate: sp, seconds: 1.5, at: t)
                    print(String(format: "%gx @%.0f초: 최대 음량 %.3f", sp, t, peak))
                }
            } catch { print("오류:", error) }
            sem.signal()
        }
        while sem.wait(timeout: .now() + 0.05) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    static func runAsync(_ dir: URL) async throws {
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "export-limit" {
            let source = try await MediaProbe.probe(dir.appendingPathComponent("fixture.mp4"))
            var p = Project()
            p.assets = [source]
            p.canvasWidth = 1280
            p.canvasHeight = 720
            p.insert(asset: source, track: 0, at: 0)
            check(ExportLimit(mb: 0) == nil && ExportLimit(mb: 100001) == nil, "잘못된 용량 제외")
            let mb = Int(ProcessInfo.processInfo.environment["EASYCUT_TEST_MB"] ?? "1") ?? 1
            let cap = ExportLimit(mb: mb)
            let maxBytes = Double(cap?.bytes ?? Int.max)
            for f in [ExportFormat.mp4H264, .mp4HEVC, .m4a] {
                let request = ExportEstimate(project: p, format: f, size: p.canvasSize, captions: true, limit: cap)
                let automatic = await AutomaticExport()
                let stale = ExportEstimate(project: p, format: f, size: p.canvasSize, captions: false, limit: cap)
                let initial = await automatic.readout(for: request)
                check(!initial.exact && initial.bytes > 0 && initial.bytes <= maxBytes,
                      "즉시 예상 용량 표시 · \(ExportEstimate.display(initial.bytes))")
                await automatic.schedule(stale)
                await automatic.schedule(request)
                let dest = dir.appendingPathComponent("test-\(mb)-\(f).\(f.ext)")
                try Data("old".utf8).write(to: dest)
                let exact = try await automatic.result(for: request)
                let reused = try await automatic.result(for: request)
                let final = await automatic.readout(for: request)
                let changed = await automatic.readout(for: stale)
                check(final.exact && final.bytes == Double(exact.bytes) && !changed.exact,
                      "완료 시 실측값으로 교체 · 설정 변경 시 이전 실측값 제외")
                let displayed = await automatic.bytes
                check(exact === reused && displayed == exact.bytes, "설정 변경 후 자동 계산 파일 재사용")
                try await exact.save(to: dest)
                let result = try await MediaProbe.probe(dest)
                let bytes = try ExportLimit.count(dest)
                check(bytes == exact.bytes, "정밀 계산과 저장 용량 일치")
                await automatic.reset()
                let repeatValue = await automatic.readout(for: request)
                check(!repeatValue.exact && repeatValue.bytes == Double(bytes), "같은 설정의 이전 실측값으로 첫 예상")
                print(String(format: "첫 예상 오차 %.1f%%", abs(initial.bytes / Double(bytes) - 1) * 100))
                let cleared = await automatic.bytes == nil
                check(cleared, "닫을 때 계산 상태 초기화")
                check(Double(bytes) <= maxBytes && abs(result.duration - p.duration) < 0.15 && result.hasAudio,
                      "\(f) · \(bytes) bytes · \(result.duration)초")
            }
            return
        }
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "data-safety" {
            await testDataSafety(dir)
            return
        }
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "recording-segments" {
            await testRecordingSegments(dir)
            return
        }
        await testDataSafety(dir)
        await testRecordingSegments(dir)
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "effects" {
            try await testEffects(dir)
            return
        }
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "video-generation" {
            try await testVideoGeneration(dir)
            return
        }
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "video-preview",
           let path = ProcessInfo.processInfo.environment["EASYCUT_VIDEO_REQUEST"] {
            let request = try JSONDecoder().decode(VideoGenerationRequest.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            let job = try await VideoGenerationJob.prepare(request: request, remotionProject: "", process: GenerationProcess()) { print($0) }
            print("생성 코드와 미리보기:", job.directory.path)
            print("적용 스킬:", job.skillSelection?.skills.map(\.id).joined(separator: ", ") ?? "없음")
            print("선택 이유:", job.skillSelection?.reason ?? "")
            check(FileManager.default.fileExists(atPath: job.directory.appendingPathComponent("applied-skills.json").path), "적용한 스킬과 버전 기록 보존")
            for preview in job.previews { print("샘플:", preview.path) }
            check(!FileManager.default.fileExists(atPath: job.directory.appendingPathComponent("render.mp4").path), "승인 전 전체 렌더링 없음")
            return
        }
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "natural-export",
           let path = ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_PROJECT"] {
            let p = try JSONDecoder().decode(Project.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            let output = dir.appendingPathComponent("natural-edit-render.mp4")
            try? FileManager.default.removeItem(at: output)
            try await Exporter.export(project: p, format: .mp4H264, size: CGSize(width: 640, height: 360), burnCaptions: true, to: output, cancel: Exporter.Box()) { _ in }
            let duration = try await AVURLAsset(url: output).load(.duration).seconds
            check(abs(duration - p.duration) < 0.2, "실제 AI 편집 프로젝트 내보내기 길이 일치")
            return
        }
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "speed-caption" {
            try await testSpeedCaptionRender(dir)
            return
        }
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "caption-text" {
            testCaptionText()
            await MainActor.run { testCaptionBindings(); testCaptionIME() }
            return
        }
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "natural" { testTimelineOps(); return }
        // EASYCUT_SELFTEST_ONLY=privacy : 개인정보 가리기 검사만
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "privacy" { try await testPrivacy(dir); return }
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "audio-polish" { try await testAudioPolish(dir); return }
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "review" { try await testReview(dir); return }
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "slider" { await testSlider(dir); return }
        if ProcessInfo.processInfo.environment["EASYCUT_SELFTEST_ONLY"] == "sync" { try await testSync(dir); return }
        print("1) 모델 연산")
        testTimelineOps()
        testCaptionText()
        await MainActor.run { testCaptionBindings(); testCaptionIME() }
        check(Updater.isNewer("1.3.0", than: "1.2.0") && Updater.isNewer("v1.10.0", than: "1.9.9")
              && !Updater.isNewer("1.2.0", than: "1.2.0") && !Updater.isNewer("1.2", than: "1.2.0") && Updater.isNewer("2.0", than: "1.99.1"),
              "업데이트 버전 비교")

        print("2) 테스트 미디어 생성 (\(dir.path))")
        let speech = dir.appendingPathComponent("speech.aiff")
        if !FileManager.default.fileExists(atPath: speech.path) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            p.arguments = ["-v", "Yuna", "-o", speech.path,
                           "안녕하세요. 오늘은 영상 편집 프로그램을 소개하겠습니다. [[slnc 1500]] 음성을 텍스트로 바꾸고, 텍스트를 지우면 영상도 같이 잘립니다. [[slnc 2500]] 정말 편리하죠?"]
            try p.run(); p.waitUntilExit()
        }
        let video = dir.appendingPathComponent("test_video.mp4")
        if !FileManager.default.fileExists(atPath: video.path) {
            try await makeTestVideo(audio: speech, to: video)
        }
        let image = dir.appendingPathComponent("logo.png")
        try makeTestImage(to: image)

        let v = try await MediaProbe.probe(video)
        let a = try await MediaProbe.probe(speech)
        let im = try await MediaProbe.probe(image)
        check(v.kind == .video && v.hasAudio && v.width == 1280, "영상 분석: \(v.kind) \(Int(v.width))x\(Int(v.height)) \(String(format: "%.2f", v.duration))초 오디오:\(v.hasAudio)")
        check(a.kind == .audio, "오디오 분석: \(String(format: "%.2f", a.duration))초")
        check(im.kind == .image, "이미지 분석: \(Int(im.width))x\(Int(im.height))")

        print("3) 음성 인식")
        var words: [Word] = []
        if Transcriber.whisperBinary != nil, let m = WhisperModel.all.first(where: \.isInstalled) {
            let t0 = Date()
            words = try await Transcriber.transcribe(url: video, engine: .whisper, language: STTLanguage.all[0], whisperModel: m) { _, _ in }
            print("  Whisper(\(m.id)) \(String(format: "%.1f", Date().timeIntervalSince(t0)))초: " + words.map { "\($0.text)[\(String(format: "%.1f", $0.start))]" }.joined(separator: " "))
            check(words.count >= 10, "Whisper 단어 \(words.count)개 인식")
        } else {
            print("  (Whisper 미설치 — 합성 대본으로 대체. Apple 인식은 앱에서 권한 허용 후 사용)")
        }
        // Apple 인식 배치 합치기 (실측 콜백 순서 재현)
        let bc = Transcriber.BatchCollector()
        bc.add([("안녕하세요", 0, 0.9)])
        bc.add([("안녕하세요.", 0, 0.9), ("오늘은", 1.0, 0.5)])
        bc.add([("음성을", 0, 0.4)])                       // 시간 미확정 중간 결과 → 버림
        bc.add([("음성을", 6.0, 0.39), ("텍스트로", 6.39, 0.6)])
        bc.add([("음성을", 6.0, 0.39), ("텍스트로", 6.39, 0.6), ("바꾸고", 6.99, 0.6)])
        bc.add([("정말", 13.47, 0.45), ("편리하죠", 13.92, 0.81)])
        check(bc.all.map(\.text) == ["안녕하세요.", "오늘은", "음성을", "텍스트로", "바꾸고", "정말", "편리하죠"], "Apple 인식 배치 합치기: \(bc.all.map(\.text).joined(separator: " "))")

        // 소리 크기 기준 무음 검출 
        let db = try await SilenceDetector.loudness(url: video)
        let th = SilenceDetector.autoThreshold(db)
        let sil = SilenceDetector.silences(db, threshold: th, minSilence: 0.8, padding: 0.1)
        print("  자동 기준 \(Int(th))dB, 무음: " + sil.map { String(format: "%.2f~%.2f", $0.lowerBound, $0.upperBound) }.joined(separator: ", "))
        check(sil.count >= 2 && sil.contains { $0.upperBound - $0.lowerBound > 1.0 }, "파형 기준 무음 \(sil.count)곳 검출 (문장 사이 1.5초·2.5초 쉼)")

        let samples = try await Transcriber.pcm16k(url: video)
        check(abs(Double(samples.count) / 16000 - v.duration) < 0.3, "오디오 16kHz 추출: \(samples.count) 샘플")
        let ch = Transcriber.chunks(samples, minLen: 3, maxLen: 6)
        check(ch.first?.lowerBound == 0 && ch.last?.upperBound == samples.count, "무음 기준 청크 분할: \(ch.count)개")
        if words.isEmpty {
            // 합성 대본: 1초 간격 단어
            words = (0..<12).map { i in Word(text: "단어\(i)", start: Double(i) * 0.7 + 0.2, end: Double(i) * 0.7 + 0.7) }
        }

        print("4) 대본 편집 → 컷")
        var p = Project()
        var va = v; va.words = words
        p.assets = [va, a, im]
        p.canvasWidth = 1280; p.canvasHeight = 720
        p.insert(asset: va, track: 0, at: 0)
        let before = p.duration
        let tw = p.timelineWords()
        let del = Set(tw[2...4].map(\.id))
        let ranges = Project.deletionRanges(selected: del, in: tw)
        p.rippleDelete(ranges: ranges)
        let removed = ranges.map { $0.upperBound - $0.lowerBound }.reduce(0, +)
        check(abs((before - p.duration) - removed) < 0.01, String(format: "단어 3개 삭제 → %.2f초 잘림 (클립 %d개)", removed, p.tracks[0].clips.count))
        let tw2 = p.timelineWords()
        check(tw2.count == tw.count - 3 && !tw2.contains { del.contains($0.id) }, "삭제된 단어가 대본에서 사라짐 (\(tw.count)→\(tw2.count))")
        let silence = p.silenceRanges(minGap: 0.8, keep: 0.15)
        print("  무음 구간: " + silence.map { String(format: "%.2f~%.2f", $0.lowerBound, $0.upperBound) }.joined(separator: ", "))
        p.captions = p.generatedCaptions()
        check(!p.captions.isEmpty, "자막 자동 생성 \(p.captions.count)개: \(p.captions.first?.text ?? "")")
        let srt = SRT.make(p.captions)
        check(SRT.parse(srt).count == p.captions.count, "SRT 저장/읽기 왕복")

        print("5) 합성 + 내보내기 (20배속 구간, 이미지, 텍스트, 자막 포함)")
        // 두 번째 클립에 이어 원본을 한 번 더 붙이고 20배속
        let id2 = p.insert(asset: va, track: 0, at: p.trackEnd(0))
        p.setSpeed(clip: id2, 20)
        let imgID = p.insert(asset: im, track: 1, at: 0.5, imageDuration: 3)
        if let loc = p.locate(clip: imgID) {
            p.tracks[loc.track].clips[loc.index].scale = 0.25
            p.tracks[loc.track].clips[loc.index].offsetX = 0.35
            p.tracks[loc.track].clips[loc.index].offsetY = -0.33
            p.tracks[loc.track].clips[loc.index].fadeIn = 0.5
        }
        p.insertText("EasyCut 테스트", track: 2, at: 0, duration: 2.5)
        p.insert(asset: a, track: 2, at: p.trackEnd(2) + 0.5)
        p.normalize()
        let expected = p.duration
        let out = dir.appendingPathComponent("export_test.mp4")
        let t0 = Date()
        try await Exporter.export(project: p, format: .mp4H264, size: CGSize(width: 1280, height: 720), burnCaptions: true, to: out, cancel: Exporter.Box()) { _ in }
        let outAsset = AVURLAsset(url: out)
        let outDur = try await outAsset.load(.duration).seconds
        let outV = try await outAsset.loadTracks(withMediaType: .video)
        let outA = try await outAsset.loadTracks(withMediaType: .audio)
        check(abs(outDur - expected) < 0.15, String(format: "내보내기 길이 %.2f초 (예상 %.2f초), %.1f초 소요", outDur, expected, Date().timeIntervalSince(t0)))
        check(!outV.isEmpty && !outA.isEmpty, "내보낸 파일에 영상·오디오 트랙 존재")
        if let vt = outV.first {
            let size = try await vt.load(.naturalSize)
            check(size == CGSize(width: 1280, height: 720), "출력 해상도 \(Int(size.width))x\(Int(size.height))")
        }
        // 확인용 프레임 추출
        let gen = AVAssetImageGenerator(asset: outAsset)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        for t in [1.5, max(0.1, p.captions.first.map { ($0.start + $0.end) / 2 } ?? 1)] {
            let (cg, _) = try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600))
            let png = dir.appendingPathComponent(String(format: "frame_%.1f.png", t))
            if let d = CGImageDestinationCreateWithURL(png as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(d, cg, nil); CGImageDestinationFinalize(d)
            }
            print("  프레임 저장: \(png.lastPathComponent)")
        }
        let m4a = dir.appendingPathComponent("export_test.m4a")
        try await Exporter.export(project: p, format: .m4a, size: .zero, burnCaptions: false, to: m4a, cancel: Exporter.Box()) { _ in }
        let m4aDur = try await AVURLAsset(url: m4a).load(.duration).seconds
        check(abs(m4aDur - expected) < 0.3, String(format: "오디오만 내보내기 %.2f초", m4aDur))

        print("5-2) MKV·WebM 가져오기 (ffmpeg 변환)")
        if let ff = MediaConverter.ffmpeg {
            let srt = dir.appendingPathComponent("embed.srt")
            try "1\n00:00:00,500 --> 00:00:02,000\n<i>내장 자막</i> 테스트\n\n2\n00:00:06,000 --> 00:00:08,000\n두 번째 자막\n".write(to: srt, atomically: true, encoding: .utf8)
            let mkv = dir.appendingPathComponent("sample.mkv")
            let webm = dir.appendingPathComponent("sample.avi")
            func ffrun(_ a: [String]) throws {
                let p = Process(); p.executableURL = URL(fileURLWithPath: ff); p.arguments = ["-y", "-loglevel", "error"] + a
                try p.run(); p.waitUntilExit()
                if p.terminationStatus != 0 { throw MediaError.failed("테스트 파일 생성 실패") }
            }
            try ffrun(["-i", video.path, "-i", srt.path, "-map", "0:v", "-map", "0:a", "-map", "1:s", "-c:v", "copy", "-c:a", "flac", "-c:s", "srt", mkv.path])
            // 재인코딩 경로 검사용: MPEG-4 Part 2 + AC-3 (H.264가 아니므로 변환 필요)
            try ffrun(["-i", video.path, "-t", "4", "-c:v", "mpeg4", "-q:v", "5", "-c:a", "ac3", webm.path])
            for f in [mkv, webm] {
                try? FileManager.default.removeItem(at: MediaConverter.cachedURL(for: f))
                let t0 = Date()
                let r = try await MediaConverter.convert(f) { _, _ in }
                let a = try await MediaProbe.probe(r.video)
                let expectDur = f == mkv ? v.duration : 4.0
                check(a.kind == .video && a.hasAudio && abs(a.duration - expectDur) < 0.2,
                      String(format: "%@ → MP4 %.1f초 (%d×%d, 오디오 %@), %.1f초 걸림", f.lastPathComponent, a.duration, Int(a.width), Int(a.height), a.hasAudio ? "있음" : "없음", Date().timeIntervalSince(t0)))
                if f == mkv {
                    check(r.subtitles.count == 2 && r.subtitles[0].text == "내장 자막 테스트", "MKV 내장 자막 \(r.subtitles.count)개 추출: \(r.subtitles.first?.text ?? "")")
                    let again = Date()
                    _ = try await MediaConverter.convert(f) { _, _ in }
                    check(Date().timeIntervalSince(again) < 1.0, "같은 파일 다시 가져오면 변환 결과 재사용")
                }
            }
        } else {
            print("  (ffmpeg 미설치 — 건너뜀)")
        }

        print("6) 프로젝트 저장/열기")
        let data = try JSONEncoder().encode(p)
        let back = try JSONDecoder().decode(Project.self, from: data)
        check(back == p, "프로젝트 JSON 왕복 (\(data.count / 1024)KB)")

        print("7) 20배속 재생")
        let built = try await CompositionBuilder.build(project: p, renderSize: CGSize(width: 640, height: 360))
        let player = await AVPlayer()
        let item = await AVPlayerItem(asset: built.composition)
        await MainActor.run {
            item.videoComposition = built.videoComposition
            item.audioMix = built.audioMix
            item.audioTimePitchAlgorithm = .spectral
            player.replaceCurrentItem(with: item)
        }
        for _ in 0..<50 where await item.status != .readyToPlay { try await Task.sleep(nanoseconds: 100_000_000) }
        let ff = await item.canPlayFastForward
        await MainActor.run { player.rate = 20 }
        let r0 = await player.currentTime().seconds
        try await Task.sleep(nanoseconds: 400_000_000)
        let rate = await player.rate
        let r1 = await player.currentTime().seconds
        await MainActor.run { player.pause() }
        print(String(format: "  canPlayFastForward=%@ rate=%.1f, 0.4초 동안 %.2f초 진행", ff ? "예" : "아니오", rate, r1 - r0))
        check((r1 - r0) > 3.0 || !ff, "20배속 재생 진행 (터보 모드 대체 가능)")

        print("8) 재생 소리 (실제 재생 중 오디오 신호 측정)")
        for sp: Float in [1, 2, 4, 8, 20] {
            let peak = try await AudioProbe.measure(built: built, rate: sp, seconds: sp >= 4 ? 0.5 : 1.0)
            print(String(format: "  %gx: 최대 음량 %.3f", sp, peak))
            if sp <= 2 { check(peak > 0.01, "\(Int(sp))배속 재생 시 소리 나옴") }
        }

        try await testPrivacy(dir)
        try await testReview(dir)
        try await testSync(dir)
    }

    /// 11) 자막 시간 검사·맞추기, 구간 내보내기, 소리 출력 장치
    static func testSync(_ dir: URL) async throws {
        print("11) 자막 시간 검사")
        let speech = dir.appendingPathComponent("sync_speech.aiff")
        if !FileManager.default.fileExists(atPath: speech.path) {
            let pr = Process()
            pr.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            pr.arguments = ["-v", "Yuna", "-o", speech.path,
                            "첫 번째 문장입니다. [[slnc 700]] 두 번째 문장은 조금 깁니다. [[slnc 700]] 세 번째입니다. [[slnc 700]] 네 번째 문장도 있습니다. [[slnc 700]] 마지막 문장입니다."]
            try pr.run(); pr.waitUntilExit()
        }
        var a = try await MediaProbe.probe(speech)
        guard Transcriber.whisperReady, let model = WhisperModel.all.first(where: \.isInstalled) else { print("  (Whisper 미설치 — 건너뜀)"); return }
        a.words = try await Transcriber.transcribe(url: a.url, engine: .whisper, language: STTLanguage.all[0], whisperModel: model) { _, _ in }
        var p = Project()
        p.assets = [a]
        p.insert(asset: a, track: 0, at: 0)
        p.captions = p.generatedCaptions()
        let store = await MainActor.run { EditorStore() }
        let base = p
        await MainActor.run { store.apply { $0 = base } }
        func run(_ name: String, _ input: [String: Any]) async -> String {
            let (out, err) = await AITools.execute(name, input, store: store)
            print("  [\(name)] " + out.replacingOccurrences(of: "\n", with: "\n    "))
            return err ? "ERROR " + out : out
        }
        let r0 = await MainActor.run { () -> Task<CaptionSyncReport, Never> in Task { await AITools.syncReport(store, from: 0, to: .infinity) } }.value
        print(String(format: "  기준: 자막 %d개 중 %d개 잼, 중앙값 %+.3f초 (", base.captions.count, r0.measures.count, r0.median) + r0.measures.map { String(format: "%+.2f", $0.offset) }.joined(separator: " ") + ")")
        check(r0.measures.count >= 3, "말 시작 찾기: 문장 앞 조용한 틈에서 \(r0.measures.count)개")
        // 자막을 0.25초 앞당겨 놓고 다시 잰다
        await MainActor.run { store.apply { $0.shiftCaptions(by: -0.25) } }
        let early = await run("check_caption_sync", [:])
        let r1 = await MainActor.run { () -> Task<CaptionSyncReport, Never> in Task { await AITools.syncReport(store, from: 0, to: .infinity) } }.value
        // 자막마다 정확히 0.25초 더 빠르게 재야 한다 (0초에 붙은 첫 자막은 더 앞당길 수 없어 제외)
        let diffs = r1.measures.compactMap { m -> Double? in
            guard m.captionStart > 0.01, let b = r0.measures.first(where: { $0.index == m.index }) else { return nil }
            return m.offset - b.offset
        }
        check(diffs.count >= 3 && diffs.allSatisfy { abs($0 - 0.25) < 0.02 } && early.contains("빠름"),
              "0.25초 앞당긴 자막을 자막마다 0.25초 빠르게 잼: " + diffs.map { String(format: "%+.3f", $0) }.joined(separator: " "))
        _ = await run("align_captions", [:])
        let r2 = await MainActor.run { () -> Task<CaptionSyncReport, Never> in Task { await AITools.syncReport(store, from: 0, to: .infinity) } }.value
        check(abs(r2.median) < 0.03, String(format: "자동 맞추기 뒤 중앙값 %+.3f초", r2.median))
        // 자막마다 다르게 틀어 놓으면 하나씩 맞춘다
        await MainActor.run {
            store.apply { q in
                for i in q.captions.indices { let d = i % 2 == 0 ? -0.3 : 0.15; q.captions[i].start += d; q.captions[i].end += d }
            }
        }
        let r3 = await MainActor.run { () -> Task<CaptionSyncReport, Never> in Task { await AITools.syncReport(store, from: 0, to: .infinity) } }.value
        check(!r3.consistent, String(format: "들쭉날쭉한 자막: 편차 %.2f초", r3.spread))
        let snapped = await run("align_captions", [:])
        let r4 = await MainActor.run { () -> Task<CaptionSyncReport, Never> in Task { await AITools.syncReport(store, from: 0, to: .infinity) } }.value
        check(snapped.contains("맞춤") && r4.measures.allSatisfy { abs($0.offset) < 0.03 }, "자막마다 맞추기: 모두 ±0.03초 안")
        let ex = await run("export_range", ["start": 1.0, "end": 3.0, "open": false])
        if let path = ex.components(separatedBy: "내보냄: ").last?.trimmingCharacters(in: .whitespaces), FileManager.default.fileExists(atPath: path) {
            check(path.hasPrefix(AITools.reviewExportDirectory.path) && !path.contains("/Movies/"), "구간 내보내기가 ~/Movies에 쓰지 않음: \(path)")
            let d = try await AVURLAsset(url: URL(fileURLWithPath: path)).load(.duration).seconds
            check(abs(d - 2.0) < 0.1, String(format: "구간 내보내기 %.2f초", d))
            try? FileManager.default.removeItem(atPath: path)
        } else {
            check(false, "구간 내보내기 파일")
        }
        check(AudioOutput.summary().hasPrefix("미리보기 소리 출력"), "소리 출력 장치: \(AudioOutput.summary())")
    }

    /// 직접 그리는 슬라이더 모양 (PNG로 저장해 눈으로 확인)
    @MainActor
    static func testSlider(_ dir: URL) {
        let view = VStack(alignment: .leading, spacing: 10) {
            EZSlider(value: .constant(0.3)).frame(width: 240)
            EZSlider(value: .constant(75), in: 0...100).controlSize(.small).frame(width: 240)
            EZSlider(value: .constant(-1), in: -1...1).frame(width: 240)
            EZSlider(value: .constant(0.6)).disabled(true).frame(width: 240)
        }
        .padding(16)
        .background(Color(nsColor: .windowBackgroundColor))
        let r = ImageRenderer(content: view)
        r.scale = 2
        guard let cg = r.cgImage else { check(false, "슬라이더 그리기"); return }
        let png = dir.appendingPathComponent("sliders.png")
        if let d = CGImageDestinationCreateWithURL(png as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(d, cg, nil); CGImageDestinationFinalize(d)
        }
        check(cg.width > 400, "슬라이더 그림 저장: \(png.lastPathComponent)")
    }

    /// 10) 편집 검토 도구: 자막 전체, 클립 경계, 구간 소리, 경계 조정·잘린 말 되살리기
    static func testReview(_ dir: URL) async throws {
        print("10) 편집 검토 도구")
        // 모델 연산
        var m = Project()
        let ma = MediaAsset(path: "/tmp/x.mp4", name: "x", kind: .video, duration: 10, width: 1920, height: 1080, hasAudio: true)
        m.assets = [ma]
        m.insert(asset: ma, track: 0, at: 0)
        m.captions = [Caption(start: 1, end: 2, text: "앞"), Caption(start: 6, end: 7, text: "뒤")]
        m.rippleDelete(from: 3, to: 5)
        let cps = m.cutPoints()
        check(cps.count == 1 && cps[0].gap == 3...5 && abs(m.duration - 8) < 1e-9, "경계 찾기: 원본 3~5초 잘림")
        var part = m
        part.restoreCut(cps[0], before: 0.5, after: 0.25)
        let pc = part.tracks[0].clips
        check(pc.count == 2 && abs(pc[0].sourceOut - 3.5) < 1e-9 && abs(pc[1].sourceIn - 4.75) < 1e-9 && abs(part.duration - 8.75) < 1e-9
              && abs(part.captions[1].start - 4.75) < 1e-9, "일부 되살리기: 앞 0.5초·뒤 0.25초, 뒤 자막도 밀림")
        var full = m
        full.restoreCut(cps[0], before: nil, after: nil)
        check(full.tracks[0].clips.count == 1 && abs(full.duration - 10) < 1e-9 && abs(full.captions[1].start - 6) < 1e-9, "전체 되살리기: 한 클립으로, 자막 제자리")
        var trim = full
        trim.adjustEdge(clip: trim.tracks[0].clips[0].id, end: true, seconds: -1, sourceDuration: 10)
        check(abs(trim.duration - 9) < 1e-9, "끝 1초 줄이기")
        let grow = trim.adjustEdge(clip: trim.tracks[0].clips[0].id, end: true, seconds: 5, sourceDuration: 10)
        check(abs(grow - 1) < 1e-9 && abs(trim.duration - 10) < 1e-9, "원본 끝까지만 늘리기")
        // 클립 경계 바로 뒤(40ms 안)에서 시작하는 구간 삭제도 정확히 (장면 저장·구간 내보내기)
        var edgeP = Project()
        edgeP.assets = [ma]
        let ea = edgeP.insert(asset: ma, track: 0, at: 0)
        edgeP.rippleDelete(from: 5, to: 7)
        edgeP.rippleDelete(from: 0, to: 5.02)
        edgeP.normalize()
        let ec = edgeP.tracks[0].clips
        check(ec.count == 1 && abs(ec[0].start) < 1e-9 && abs(ec[0].sourceIn - 7.02) < 1e-6 && abs(edgeP.duration - 2.98) < 1e-6,
              String(format: "경계 0.02초 뒤부터 자르기: 남은 %.2f초", edgeP.duration))
        _ = ea
        // 경계 늘렸다 줄이기: 다른 트랙(배경음악)은 잘리지 않고 원래대로
        var bgm = Project()
        let music = MediaAsset(path: "/tmp/m.m4a", name: "m", kind: .audio, duration: 30, width: 0, height: 0, hasAudio: true)
        bgm.assets = [ma, music]
        bgm.insert(asset: ma, track: 0, at: 0)
        bgm.rippleDelete(from: 5, to: 7)
        bgm.insert(asset: music, track: 1, at: 0)
        if let loc = bgm.locate(clip: bgm.tracks[1].clips[0].id) { bgm.tracks[loc.track].clips[loc.index].sourceOut = 8 }
        let bgmBefore = bgm
        let bid = bgm.tracks[0].clips[1].id
        bgm.adjustEdge(clip: bid, end: false, seconds: 1, sourceDuration: 10)
        bgm.adjustEdge(clip: bid, end: false, seconds: -1, sourceDuration: 10)
        check(bgm.tracks[1].clips.count == 1 && bgm.tracks[1].clips[0].sourceOut == 8 && bgm.tracks[0].clips[1].sourceIn == 7
              && abs(bgm.duration - bgmBefore.duration) < 1e-9, "늘렸다 줄이기: 원래대로, 배경음악은 안 잘림")

        // 실제 말소리로 AI 도구
        let speech = dir.appendingPathComponent("review_speech.aiff")
        if !FileManager.default.fileExists(atPath: speech.path) {
            let pr = Process()
            pr.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            pr.arguments = ["-v", "Yuna", "-o", speech.path, "오늘은 날씨가 정말 좋습니다. 공원에 산책하러 가겠습니다."]
            try pr.run(); pr.waitUntilExit()
        }
        var a = try await MediaProbe.probe(speech)
        guard Transcriber.whisperReady, let model = WhisperModel.all.first(where: \.isInstalled) else {
            print("  (Whisper 미설치 — 실제 소리 검사 건너뜀)")
            return
        }
        a.words = try await Transcriber.transcribe(url: a.url, engine: .whisper, language: STTLanguage.all[0], whisperModel: model) { _, _ in }
        let ws = a.words ?? []
        print("  대본: " + ws.map { String(format: "%@[%.2f-%.2f]", $0.text, $0.start, $0.end) }.joined(separator: " "))
        guard ws.count >= 5 else { check(false, "받아쓴 단어가 너무 적음 (\(ws.count))"); return }
        // 셋째 단어 가운데부터 다섯째 단어 가운데까지 잘라 말이 끊기게 만든다
        let cutA = (ws[2].start + ws[2].end) / 2, cutB = (ws[4].start + ws[4].end) / 2
        var p = Project()
        p.assets = [a]
        p.insert(asset: a, track: 0, at: 0)
        p.captions = p.generatedCaptions(maxChars: 20)
        p.rippleDelete(from: cutA, to: cutB)
        let store = await MainActor.run { EditorStore() }
        let cut = p
        await MainActor.run { store.apply { $0 = cut } }
        func run(_ name: String, _ input: [String: Any]) async -> String {
            let (out, err) = await AITools.execute(name, input, store: store)
            print("  [\(name)] " + out.replacingOccurrences(of: "\n", with: "\n    "))
            return err ? "ERROR " + out : out
        }
        let caps = await run("get_captions", [:])
        check(caps.contains("[0]") && !caps.hasPrefix("ERROR"), "get_captions: 번호·시간·내용")
        let clips = await run("get_clips", [:])
        check(clips.contains("잘림") && clips.contains(ws[3].text), "get_clips: 잘린 원본 구간과 잘린 말")
        let heard = await run("listen_range", ["start": max(0, cutA - 1.5), "end": cutA + 1.5, "recognize": true])
        check(heard.contains("◐") && heard.contains("다시 받아쓴 원음"), "listen_range: 경계에 걸린 말 표시 + 원음 받아쓰기")
        let before = await MainActor.run { store.project.duration }
        let restored = await run("restore_cut", ["time": cutA])
        let after = await MainActor.run { store.project.duration }
        let one = await MainActor.run { store.project.tracks[0].clips.count }
        check(restored.contains("되살림") && abs(after - a.duration) < 0.01 && one == 1,
              String(format: "restore_cut: %.2f초 → %.2f초 (원본 %.2f초), 클립 %d개", before, after, a.duration, one))
        let undo = await run("undo", [:])
        let id = await MainActor.run { store.project.tracks[0].clips[0].id.uuidString }
        let edge = await run("adjust_clip_edge", ["clip_id": id, "edge": "end", "seconds": 0.3])
        check(!undo.hasPrefix("ERROR") && edge.contains("되살림"), "adjust_clip_edge: 앞 클립 끝 0.3초 늘리기")
    }

    /// 9) 개인정보 찾기·가리기: 글자 형태 → 영상 OCR → 가린 뒤 다시 읽어도 안 보이는지
    static func testPrivacy(_ dir: URL) async throws {
        print("9) 개인정보 가리기")
        let o = PrivacyScanner.Options()
        func kinds(_ s: String, _ opt: PrivacyScanner.Options = o) -> [String] { PrivacyScanner.matches(in: s, options: opt).map(\.label) }
        check(kinds("연락처: 010-1234-5678") == ["전화번호"], "형태: 휴대폰 번호")
        check(kinds("tel 02)123-4567") == ["전화번호"], "형태: 지역 번호")
        check(kinds("+82 10 1234 5678") == ["전화번호"], "형태: +82 번호")
        check(kinds("주민번호 900101-1234567") == ["주민등록번호"], "형태: 주민등록번호")
        check(kinds("900101-1******") == ["주민등록번호"], "형태: 뒷자리 가린 주민번호")
        check(kinds("메일 Hong.Gil@example.co.kr 로") == ["이메일"], "형태: 이메일")
        check(kinds("카드 1234-5678-9012-3456") == ["카드번호"], "형태: 카드번호")
        check(kinds("국민 123456-78-901234") == ["계좌번호"], "형태: 계좌번호")
        check(kinds("Ol0-1234-5678") == ["전화번호"], "형태: OCR 오인식(O→0, l→1) 보정")
        check(kinds("2024-01-15 회의, 버전 1.8.2, 3,000원, 12:30") == [], "형태: 날짜·버전·금액은 무시")
        var ko = o; ko.patterns = false; ko.keywords = ["홍길동"]
        let km = PrivacyScanner.matches(in: "작성자 홍 길동 님", options: ko)
        check(km.count == 1 && km[0].range == 4..<8, "지정한 글자: 띄어쓰기 무시")

        let base = CIImage(color: CIColor(red: 0.2, green: 0.5, blue: 0.9)).cropped(to: CGRect(x: 0, y: 0, width: 1280, height: 720))
        let regions = BlurStyle.allCases.map { BlurRegion(x: 0.1, y: 0.1, w: 0.2, h: 0.2, start: 0, end: 5, style: $0) }
        for r in regions {
            check(Effects.blurRegions(base, [r], sourceTime: 1).extent == base.extent, "가리기(\(r.style.rawValue)): 크기 유지")
        }

        // 글자가 나오는 영상 만들기: 0~3초 전화번호, 3~6초 이메일, 내내 이름
        var p = Project()
        p.canvasWidth = 1280; p.canvasHeight = 720
        var phone = TextStyle.title; phone.fontSize = 60; phone.positionY = 0.3
        var mail = phone; mail.positionY = 0.55
        var name = phone; name.positionY = 0.8; name.fontSize = 48
        func text(_ t: String, _ st: TextStyle, track: Int, at: Double, dur: Double) {
            let id = p.insertText(t, track: track, at: at, duration: dur)
            if let loc = p.locate(clip: id) { p.tracks[loc.track].clips[loc.index].textStyle = st }
        }
        text("연락처 010-2345-6789", phone, track: 0, at: 0, dur: 3)
        text("이메일 kim.minsu@example.com", mail, track: 1, at: 3, dur: 3)
        text("담당 홍길동 과장", name, track: 2, at: 0, dur: 6)
        p.normalize()
        let src = dir.appendingPathComponent("privacy_src.mp4")
        try? FileManager.default.removeItem(at: src)
        try await Exporter.export(project: p, format: .mp4H264, size: CGSize(width: 1280, height: 720), burnCaptions: false, to: src, cancel: Exporter.Box()) { _ in }
        let va = try await MediaProbe.probe(src)
        var opt = PrivacyScanner.Options()
        opt.keywords = ["홍길동"]
        let t0 = Date()
        let found = try await PrivacyScanner.scan(asset: va, from: 0, to: va.duration, options: opt) { _ in }
        print(String(format: "  %.1f초 영상 %.1f초 만에 %d곳: ", va.duration, Date().timeIntervalSince(t0), found.count)
              + found.map { String(format: "%@ %.1f~%.1f [%.2f,%.2f]", $0.label, $0.start, $0.end, $0.y, $0.h) }.joined(separator: ", "))
        let ph = found.filter { $0.label == "전화번호" }
        let em = found.filter { $0.label == "이메일" }
        let nm = found.filter { $0.label == "지정한 글자" }
        check(ph.count == 1 && ph[0].start <= 0.01 && ph[0].end >= 2.9 && ph[0].end <= 4, "영상: 전화번호 0~3초")
        check(em.count == 1 && em[0].start >= 2 && em[0].start <= 3.01 && em[0].end >= 5.9, "영상: 이메일 3~6초")
        check(nm.count == 1 && nm[0].end >= 5.9, "영상: 지정한 이름 내내")
        if let r = ph.first { check(r.y < 0.3 && r.y + r.h > 0.3 && r.x > 0.2, "영상: 전화번호 위치 (글자 부분만)") }

        // 가린 영상을 다시 읽으면 개인정보가 안 보여야 한다
        var q = Project()
        q.canvasWidth = 1280; q.canvasHeight = 720
        q.assets = [va]
        let cid = q.insert(asset: va, track: 0, at: 0)
        if let loc = q.locate(clip: cid) { q.tracks[loc.track].clips[loc.index].blurs = found }
        for t in [1.0, 4.0] {
            let png = dir.appendingPathComponent(String(format: "privacy_%.0f.png", t))
            try await Exporter.snapshot(project: q, time: t, to: png)
            guard let isrc = CGImageSourceCreateWithURL(png as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(isrc, 0, nil) else {
                check(false, "가린 장면 읽기"); continue
            }
            let left = PrivacyScanner.scan(img, options: opt)
            let lines = PrivacyScanner.textLines(img).map(\.text)
            check(left.isEmpty, String(format: "가린 뒤 %.0f초 장면에 개인정보 없음 (읽힌 글자: %@)", t, lines.joined(separator: " / ")))
        }

        // 사진
        let still = dir.appendingPathComponent("privacy_still.png")
        try await Exporter.snapshot(project: p, time: 1, to: still)
        let ia = try await MediaProbe.probe(still)
        let ifound = try await PrivacyScanner.scan(asset: ia, from: 0, to: 0, options: opt) { _ in }
        check(Set(ifound.map(\.label)) == ["전화번호", "지정한 글자"], "사진: 전화번호·이름 찾기")
    }

    static func testCaptionText() {
        var p = Project()
        let caption = Caption(start: 0, end: 3, text: "기존 자막")
        p.captions = [caption]
        p.captions[0].text = ""
        p.normalize()
        check(p.captions.count == 1 && p.captions.first?.id == caption.id,
              "자막 입력: 글자를 모두 지워도 자막 ID 유지")
        guard p.captions.count == 1 else { return }
        p.captions[0].text = " \n "
        p.normalize()
        check(p.captions.count == 1, "자막 입력: 공백·줄바꿈 상태에서도 편집 유지")
        p.captions[0].text = "새 자막 입력"
        p.normalize()
        check(p.captions.first?.text == "새 자막 입력" && p.captions.first?.id == caption.id,
              "자막 입력: 지운 뒤 새 한글 입력")
        p.captions.append(Caption(start: 3, end: 5, text: ""))
        let restored = try? JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
        check(restored?.captions.count == 2 && restored?.captions.last?.text == "",
              "자막 입력: 빈 자막도 프로젝트 저장·읽기 유지")
        p.captions.append(Caption(start: 5, end: 7, text: "다음 자막"))
        let srt = SRT.make(p.captions)
        check(SRT.parse(srt).map(\.text) == ["새 자막 입력", "다음 자막"] && srt.contains("2\n00:00:05,000"),
              "SRT: 편집 중 빈 자막 제외·연속 번호 유지")
        p.captions.append(Caption(start: 8, end: 8.01, text: "너무 짧음"))
        p.normalize()
        check(p.captions.count == 3, "자막 정리: 길이가 없는 조각은 계속 제거")
    }

    @MainActor
    static func testCaptionBindings() {
        let store = EditorStore()
        let caption = Caption(start: 0, end: 3, text: "원래 자막")
        store.apply { $0.captions = [caption] }
        let list = store.captionTextBinding(caption.id)
        let inspector = store.captionTextBinding(caption.id)
        list.wrappedValue = "목록에서 수정"
        check(inspector.wrappedValue == "목록에서 수정", "자막 동기화: 목록 수정 즉시 인스펙터 반영")
        inspector.wrappedValue += " 후 이어쓰기"
        check(list.wrappedValue == "목록에서 수정 후 이어쓰기", "자막 동기화: 인스펙터에서 이어 써도 이전 값으로 덮어쓰지 않음")
        store.undo()
        check(list.wrappedValue == "원래 자막" && inspector.wrappedValue == "원래 자막", "자막 동기화: 실행 취소가 두 입력칸에 반영")
        store.redo()
        check(inspector.wrappedValue == "목록에서 수정 후 이어쓰기", "자막 동기화: 다시 실행 반영")
        inspector.wrappedValue = ""
        check(store.project.captions.count == 1 && list.wrappedValue.isEmpty, "자막 동기화: 전체 삭제 후에도 두 입력칸 유지")
        for text in ["ㅎ", "하", "한", "한ㄱ", "한그", "한글"] { list.wrappedValue = text }
        check(inspector.wrappedValue == "한글", "자막 동기화: 연속 한글 값 변경 반영")
        var replacement = Project()
        replacement.captions = [Caption(id: caption.id, start: 0, end: 3, text: "다른 프로젝트")]
        store.apply { $0 = replacement }
        check(list.wrappedValue == "다른 프로젝트" && inspector.wrappedValue == "다른 프로젝트", "자막 동기화: 같은 자막 ID의 프로젝트를 열어도 최신 값 사용")
        store.apply { $0.captions = [] }
        inspector.wrappedValue = "삭제된 자막"
        check(store.project.captions.isEmpty, "자막 동기화: 삭제된 자막은 입력으로 되살리지 않음")
    }

    @MainActor
    static func testCaptionIME() {
        var value = "한"
        let coordinator = CaptionTextEditor.Coordinator(text: Binding(get: { value }, set: { value = $0 }))
        let editor = CaptionNSTextView(usingTextLayoutManager: false)
        editor.onTextChange = { [weak editor] in if let editor { coordinator.publish(editor) } }
        editor.string = "입력 중"
        coordinator.synchronize(editor, value: "한")
        check(editor.string == "입력 중", "자막 IME: 조합 전환 중 같은 모델 값의 echo 무시")
        editor.string = "한"
        editor.setMarkedText("ㄱ", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 1, length: 0))
        let composing = editor.string
        check(value == composing, "자막 IME: 실제 setMarkedText 호출이 자동으로 모델 반영")
        check(editor.hasMarkedText(), "자막 IME: 조합 상태 준비")
        coordinator.synchronize(editor, value: "한")
        check(editor.string == composing && editor.hasMarkedText(), "자막 IME: 모델 갱신이 조합 문자열을 덮어쓰지 않음")
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: editor))
        check(value == composing, "자막 IME: 조합 중 마지막 글자도 모델에 전달")
        _ = editor.resignFirstResponder()
        check(!editor.hasMarkedText() && value == editor.string, "자막 IME: 포커스 이동 때 조합을 확정해 외부 수정 허용")
        editor.string = "한글"
        coordinator.textDidEndEditing(Notification(name: NSText.didEndEditingNotification, object: editor))
        check(value == "한글", "자막 IME: 포커스 이동 때 마지막 글자 반영")
        coordinator.synchronize(editor, value: "다른 입력칸 수정")
        check(editor.string == "다른 입력칸 수정" && value == "한글", "자막 IME: 외부 수정 반영 중 이전 문자열 재발행 방지")
        editor.string = ""
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: editor))
        check(value.isEmpty, "자막 IME: 전체 삭제 반영")
    }

    static func testTimelineOps() {
        check(NaturalEdit.filenameRequest("강의_말줄이고_3분.mp4") == "말줄이고 · 3분", "파일명 편집: 제목·확장자 제외")
        check(NaturalEdit.filenameRequest("일반영상.mp4").isEmpty, "일반 파일명은 편집 지시 아님")
        let voiceAsset = UUID(), voiceClip = UUID()
        func voiceWord(_ text: String, _ start: Double, _ end: Double) -> TimelineWord {
            TimelineWord(word: Word(text: text, start: start, end: end), assetID: voiceAsset, clipID: voiceClip, track: 0, start: start, end: end)
        }
        let commands = NaturalEdit.commands([voiceWord("편집아,", 0, 0.3), voiceWord("여기", 0.4, 0.6), voiceWord("확대해줘.", 0.7, 1), voiceWord("이제", 1.1, 1.4), voiceWord("설명합니다", 1.5, 2)])
        check(commands.count == 1 && commands[0].end == 1, "음성 지시: 문장 끝에서 멈추고 설명 보존")
        let recordedCommand = NaturalEdit.commands([voiceWord("편집아,", 9.17, 9.93), voiceWord("이", 9.93, 10.25), voiceWord("영상의", 10.25, 10.65), voiceWord("소리를", 10.65, 11.03), voiceWord("꺼주어", 11.03, 13), voiceWord("설명을", 13.65, 14.09), voiceWord("이어갑니다.", 14.09, 15.11)])
        check(recordedCommand.count == 1 && recordedCommand[0].end == 13 && !recordedCommand[0].text.contains("설명"), "실제 녹음 회귀: 지시 뒤 정상 설명 보존")
        check(NaturalEdit.commands([voiceWord("일반", 0, 0.5), voiceWord("설명", 0.6, 1)]).isEmpty, "호출어 없는 설명 보존")

        var p = Project()
        let a = MediaAsset(path: "/tmp/x.mp4", name: "x", kind: .video, duration: 10, width: 1920, height: 1080, hasAudio: true)
        p.assets = [a]
        let id = p.insert(asset: a, track: 0, at: 0)
        check(p.duration == 10, "클립 추가: 10초")
        let right = p.split(clip: id, at: 4)
        check(p.tracks[0].clips.count == 2 && p.clip(right!)!.sourceIn == 4, "분할: 4초에서 둘로")
        p.delete(clips: [id], ripple: true)
        check(abs(p.duration - 6) < 1e-9 && p.tracks[0].clips[0].start == 0, "리플 삭제: 뒤 클립이 당겨짐")
        p.setSpeed(clip: right!, 2)
        check(abs(p.duration - 3) < 1e-9, "2배속: 6초 → 3초")
        p.setSpeed(clip: right!, 20)
        check(abs(p.duration - 0.3) < 1e-9, "20배속: 6초 → 0.3초")
        p.setSpeed(clip: right!, 1)
        p.rippleDelete(from: 1, to: 2)
        check(abs(p.duration - 5) < 1e-9 && p.tracks[0].clips.count == 2, "구간 리플 삭제 1~2초")
        let second = p.tracks[0].clips[1]
        check(abs(second.start - 1) < 1e-9 && abs(second.sourceIn - 6) < 1e-9, "구간 삭제 후 원본 위치 유지")
        p.trimEnd(clip: second.id, to: 3, maxSource: 10)
        check(abs(p.duration - 3) < 1e-9, "끝 트림")
        let b = p.insert(asset: a, track: 0, at: 1.5)
        check(p.clip(b)!.start >= 1.5 && p.tracks[0].clips.count == 3, "겹침 해결: 겹친 클립 밀어내기")
        // 영어 번역
        check(Loc.translate("3개 파일을 가져왔습니다", force: true) == "Imported 3 file(s)", "영어: 값이 든 문장")
        check(Loc.translate("음성 인식 중… (2/5) · 남은 시간 약 1:20", force: true) == "Recognizing speech… (2/5) · about 1:20 left", "영어: 겹친 문장")
        check(Loc.translateKey("%lld개 클립 선택됨") == "%lld clips selected", "영어: SwiftUI 키")
        check(Loc.translate("트랙 2", force: true) == "Track 2" && Loc.translate("무음 제거", force: true) == "Remove silences", "영어: 트랙 이름·도구")
        check(Loc.translate("영상이름.mp4", force: true) == "영상이름.mp4", "영어: 모르는 문장은 그대로")
        // 화면 효과
        let base = CIImage(color: CIColor(red: 0.2, green: 0.5, blue: 0.9)).cropped(to: CGRect(x: 0, y: 0, width: 1280, height: 720))
        let circ = Effects.shape(base, .circle)
        check(circ.extent.size == CGSize(width: 720, height: 720), "모양: 원은 가운데 정사각형")
        check(Effects.shape(base, .rounded).extent == base.extent, "모양: 둥근 사각형은 크기 유지")
        let clicked = Effects.clicks(base, marks: [ClickMark(t: 1, x: 0.5, y: 0.5)], sourceTime: 1.2)
        check(clicked.extent == base.extent, "클릭 강조: 크기 유지")
        check(Effects.personBackground(base, effect: .blur).extent == base.extent, "인물 배경 흐림: 사람 없어도 안전")
        // 그룹 · 합치기
        var g = Project()
        g.assets = [a]
        let g1 = g.insert(asset: a, track: 0, at: 0)
        let g2 = g.split(clip: g1, at: 3)!
        let g3 = g.split(clip: g2, at: 6)!
        g.move(clip: g3, toTrack: 0, start: 8)            // 6~10초 조각을 8초로 (2초 빈틈)
        g.join([g1, g2, g3])
        check(g.tracks[0].clips.count == 1 && abs(g.duration - 10) < 1e-9 && g.tracks[0].clips[0].sourceOut == 10,
              "합치기: 잘린 조각 3개 → 원래 한 클립 (빈틈 제거)")
        let b1 = g.insert(asset: a, track: 1, at: 0)
        let b2 = g.insert(asset: a, track: 1, at: 12)
        g.setSpeed(clip: b2, 2)
        g.join([b1, b2])
        let t1 = g.tracks[1].clips
        check(t1.count == 2 && abs(t1[1].start - 10) < 1e-9 && t1[0].groupID != nil && t1[0].groupID == t1[1].groupID,
              "합치기: 다른 클립은 빈틈 없이 붙이고 그룹으로")
        check(g.groupMembers(of: [b1]) == [b1, b2], "그룹: 하나를 고르면 함께 선택")
        g.ungroup([b1])
        check(g.groupMembers(of: [b1]) == [b1], "그룹 해제")
        var q = Project()
        q.captions = [Caption(start: 0, end: 2, text: "a"), Caption(start: 3, end: 5, text: "b"), Caption(start: 6, end: 8, text: "c")]
        q.rippleDelete(from: 4, to: 7)
        check(q.captions.count == 3 && abs(q.captions[1].end - 4) < 1e-9 && abs(q.captions[2].start - 4) < 1e-9 && abs(q.captions[2].end - 5) < 1e-9, "자막도 함께 잘림")

        // 자막 구간째 순서 바꾸기 / 삭제
        var v = Project()
        v.assets = [a]
        v.insert(asset: a, track: 0, at: 0)
        v.captions = [Caption(start: 0, end: 2, text: "A"), Caption(start: 2.2, end: 5, text: "B"), Caption(start: 5.5, end: 9, text: "C")]
        let cID = v.captions[2].id
        if let sp = v.span(ofCaption: cID) { v.moveRange(from: sp.lowerBound, to: sp.upperBound, insertAt: 0) }
        check(v.captions.map(\.text) == ["C", "A", "B"] && abs(v.duration - 10) < 1e-6 && abs(v.tracks[0].clips[0].sourceIn - 5.5) < 1e-6,
              "자막 C를 맨 앞으로 → 영상도 C 구간(5.5초~)부터 시작, 길이 그대로")
        var w = Project()
        w.assets = [a]
        w.insert(asset: a, track: 0, at: 0)
        w.captions = [Caption(start: 0, end: 2, text: "A"), Caption(start: 2.2, end: 5, text: "B"), Caption(start: 5.5, end: 9, text: "C")]
        let bSpan = w.span(ofCaption: w.captions[1].id)!
        w.captions.removeAll { $0.text == "B" }
        w.rippleDelete(ranges: [bSpan])
        check(abs(w.duration - (10 - 3.3)) < 1e-6 && w.captions.map(\.text) == ["A", "C"] && abs(w.captions[1].start - 2.2) < 1e-6,
              "자막 B 삭제 → 영상 3.3초 함께 삭제, 뒤 자막 당겨짐")
        var r = Project()
        r.assets = [a]
        let r1 = r.insert(asset: a, track: 0, at: 0)
        _ = r.split(clip: r1, at: 4)
        let first = r.tracks[0].clips[0].id
        r.reorder(clip: first, pointer: 9)
        check(abs(r.tracks[0].clips[0].sourceIn - 4) < 1e-6 && abs(r.tracks[0].clips[1].start - 6) < 1e-6 && abs(r.duration - 10) < 1e-6,
              "트랙 1 클립 끌어서 순서 바꾸기 (앞 조각을 뒤로)")

        // Whisper가 마지막 세그먼트 끝(14.12초)을 오디오 길이(13.14초)보다 길게 알려 준 실제 사례
        let json = #"{"transcription":[{"offsets":{"from":11600,"to":14120},"text":" same words","tokens":[{"text":" same","t_dtw":1175},{"text":" words","t_dtw":1222}]}]}"#
        let raw = Transcriber.parseWhisperFull(Data(json.utf8))
        let clamped = Transcriber.clamp(raw, to: 13.14)
        check(raw.last.map { $0.end > 14 } == true && clamped.last.map { abs($0.end - 13.14) < 1e-9 && $0.start < 13.14 } == true,
              "Whisper 단어 끝이 오디오 길이를 넘지 않음 (\(String(format: "%.2f", raw.last?.end ?? 0))→\(String(format: "%.2f", clamped.last?.end ?? 0))초)")
        var z = Project()
        var za = MediaAsset(path: "/tmp/z.mp4", name: "z", kind: .video, duration: 13.14, width: 1920, height: 1080, hasAudio: true)
        za.words = [Word(text: "words", start: 12.07, end: 16.3)]
        z.assets = [za]
        z.insert(asset: za, track: 0, at: 0)
        let lost = z.timelineWords().isEmpty
        z.assets[0].words = Transcriber.clamp(za.words!, to: 13.14)
        check(lost && z.timelineWords().count == 1, "영상 끝을 넘은 마지막 단어가 대본에서 사라지지 않음")
    }

    static func makeTestImage(to url: URL) throws {
        let w = 400, h = 400
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0.8, blue: 0.1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 20, y: 20, width: 360, height: 360))
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 120, y: 220, width: 50, height: 70))
        ctx.fillEllipse(in: CGRect(x: 230, y: 220, width: 50, height: 70))
        ctx.fill(CGRect(x: 120, y: 110, width: 160, height: 30))
        let img = ctx.makeImage()!
        let d = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(d, img, nil)
        CGImageDestinationFinalize(d)
    }

    /// 프레임 번호가 찍힌 테스트 영상 + 음성
    static func makeTestVideo(audio: URL, to url: URL) async throws {
        let audioAsset = AVURLAsset(url: audio)
        let dur = try await audioAsset.load(.duration).seconds
        let silent = AppPaths.temp.appendingPathComponent("silent_\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: silent, fileType: .mov)
        let w = 1280, h = 720
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        let frames = Int(dur * 30) + 1
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            guard let pb else { continue }
            CVPixelBufferLockBaseAddress(pb, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            let hue = CGFloat(i % 300) / 300
            ctx.setFillColor(NSColor(hue: hue, saturation: 0.5, brightness: 0.45, alpha: 1).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.25).cgColor)
            ctx.fill(CGRect(x: CGFloat(i * 8 % w), y: 0, width: 40, height: CGFloat(h)))
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            let s = String(format: "%.2f초", Double(i) / 30) as NSString
            s.draw(at: NSPoint(x: 60, y: 300), withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 110, weight: .bold), .foregroundColor: NSColor.white])
            NSGraphicsContext.current = nil
            CVPixelBufferUnlockBaseAddress(pb, [])
            adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()

        let comp = AVMutableComposition()
        let vAsset = AVURLAsset(url: silent)
        let vSrc = try await vAsset.loadTracks(withMediaType: .video)[0]
        let aSrc = try await audioAsset.loadTracks(withMediaType: .audio)[0]
        let range = CMTimeRange(start: .zero, duration: CMTime(seconds: dur, preferredTimescale: 600))
        try comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(range, of: vSrc, at: .zero)
        try comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(range, of: aSrc, at: .zero)
        let ex = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality)!
        ex.outputURL = url
        ex.outputFileType = .mp4
        await withCheckedContinuation { c in ex.exportAsynchronously { c.resume() } }
        try? FileManager.default.removeItem(at: silent)
        if ex.status != .completed { throw MediaError.failed("테스트 영상 생성 실패: \(ex.error?.localizedDescription ?? "")") }
    }
}

import MediaToolbox

/// 재생 중인 오디오를 탭으로 잡아 최대 음량 측정 (진단용)
enum AudioProbe {
    final class Box: @unchecked Sendable { var peak: Float = 0 }

    static func measure(built: BuiltComposition, rate: Float, seconds: Double, at start: Double = 0.3) async throws -> Float {
        let box = Box()
        let item = AVPlayerItem(asset: built.composition)
        item.videoComposition = built.videoComposition
        item.audioTimePitchAlgorithm = .spectral
        let mix = AVMutableAudioMix()
        var params: [AVMutableAudioMixInputParameters] = []
        for p in built.audioMix.inputParameters {
            guard let mp = p.mutableCopy() as? AVMutableAudioMixInputParameters else { continue }
            var cb = MTAudioProcessingTapCallbacks(
                version: kMTAudioProcessingTapCallbacksVersion_0,
                // 탭은 측정이 끝난 뒤에도 잠시 돌 수 있으므로 box를 붙잡고 있다가 탭이 끝날 때 놓는다
                clientInfo: UnsafeMutableRawPointer(Unmanaged.passRetained(box).toOpaque()),
                init: { _, info, storage in storage.pointee = info },
                finalize: { tap in Unmanaged<Box>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
                prepare: nil, unprepare: nil,
                process: { tap, frames, _, abl, framesOut, flagsOut in
                    guard MTAudioProcessingTapGetSourceAudio(tap, frames, abl, flagsOut, nil, framesOut) == noErr else { return }
                    let b = Unmanaged<Box>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                    for buf in UnsafeMutableAudioBufferListPointer(abl) {
                        guard let d = buf.mData?.assumingMemoryBound(to: Float.self) else { continue }
                        let n = Int(buf.mDataByteSize) / 4
                        for i in 0..<n { b.peak = max(b.peak, abs(d[i])) }
                    }
                })
            #if compiler(>=6.4)
            var tap: MTAudioProcessingTap?
            if MTAudioProcessingTapCreate(kCFAllocatorDefault, &cb, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr {
                mp.audioTapProcessor = tap
            }
            #else
            var tap: Unmanaged<MTAudioProcessingTap>?
            if MTAudioProcessingTapCreate(kCFAllocatorDefault, &cb, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr {
                mp.audioTapProcessor = tap?.takeRetainedValue()
            }
            #endif
            params.append(mp)
        }
        mix.inputParameters = params
        item.audioMix = mix
        let player = AVPlayer(playerItem: item)
        player.volume = 0 // 스피커로는 내보내지 않음
        player.automaticallyWaitsToMinimizeStalling = false
        for _ in 0..<50 where item.status != .readyToPlay { try await Task.sleep(nanoseconds: 100_000_000) }
        await player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player.rate = rate
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        player.pause()
        return box.peak
    }
}
