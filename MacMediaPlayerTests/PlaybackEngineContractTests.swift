import AppKit
import AVFAudio
import Foundation
import OpenGL.GL3
import Testing
@testable import MacMediaPlayer

@MainActor
@Suite(.serialized)
struct LibMPVPlaybackEngineContractTests {
    private struct QualificationEvent: Decodable {
        let kind: String
        let loadID: UInt64?
        let monotonicMilliseconds: Double
        let positionSeconds: Double?
        let seekTargetSeconds: Double?
        let videoToolboxActive: Bool?
        let outputDroppedFrames: Int?
        let fileName: String?
        let succeeded: Bool?

        static func read(_ log: String) throws -> [Self] {
            let decoder = JSONDecoder()
            return try log.split(separator: "\n").map { try decoder.decode(Self.self, from: Data($0.utf8)) }
        }
    }

    @Test("内部资格记录器默认关闭")
    func qualificationRecorderIsDisabledWithoutMarker() throws {
        let supportDirectory = FileManager.default.temporaryDirectory
            .appending(path: "qualification-disabled-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: supportDirectory) }

        #expect(InternalQualificationRecorder.enabledRecorder(
            applicationSupportDirectory: supportDirectory
        ) == nil)
    }

    @Test("未启用内部资格记录时不安装采样 handler")
    func qualificationSamplingHandlerIsAbsentWithoutRecorder() {
        #expect(LibMPVPlaybackEngine.qualificationEventHandler(for: nil) == nil)
    }

    @Test("内部资格记录只入队而不在调用线程同步写盘")
    func qualificationRecorderEnqueuesWritesOffTheCallingThread() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "qualification-queued-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logURL = directory.appending(path: InternalQualificationRecorder.logName)
        let writerQueue = DispatchQueue(label: "qualification-recorder-test-writer")
        writerQueue.suspend()
        var writerQueueIsSuspended = true
        defer {
            if writerQueueIsSuspended {
                writerQueue.resume()
            }
        }
        let recorder = try InternalQualificationRecorder(
            fileURL: logURL,
            writerQueue: writerQueue
        )

        recorder.recordSubtitleFrame(
            fileName: "qualification-subtitle-frame-0001.png",
            capture: MPVClientScreenshotCapture(
                succeeded: true,
                loadID: 7,
                position: NSNumber(value: 12.5),
                monotonicMilliseconds: 123
            )
        )
        #expect(try Data(contentsOf: logURL).isEmpty)

        writerQueue.resume()
        writerQueueIsSuspended = false
        await recorder.flush()

        let log = try String(contentsOf: logURL, encoding: .utf8)
        #expect(log.contains("\"kind\":\"session_started\""))
        #expect(log.contains("\"kind\":\"subtitle_frame_captured\""))
    }

    @Test("截图时刻不可读时资格记录明确失败且不伪造位置")
    func qualificationRecorderRejectsScreenshotWithoutExactPosition() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "qualification-missing-position-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logURL = directory.appending(path: InternalQualificationRecorder.logName)
        let recorder = try InternalQualificationRecorder(fileURL: logURL)

        recorder.recordSubtitleFrame(
            fileName: "qualification-subtitle-frame-0001.png",
            capture: MPVClientScreenshotCapture(succeeded: true, loadID: 7, position: nil, monotonicMilliseconds: 123)
        )
        await recorder.flush()

        let lines = try String(contentsOf: logURL, encoding: .utf8).split(separator: "\n")
        let recordData = try #require(lines.last?.data(using: .utf8))
        let record = try #require(
            JSONSerialization.jsonObject(with: recordData) as? [String: Any]
        )
        #expect(record["kind"] as? String == "subtitle_frame_captured")
        #expect(record["succeeded"] as? Bool == false)
        #expect(record["positionSeconds"] is NSNull)
    }

    @Test("显式启用的内部资格记录器只写脱敏播放指标", arguments: [true, false])
    func qualificationRecorderWritesPrivacySafeRealEngineMetrics(hardware: Bool) async throws {
        let supportDirectory = FileManager.default.temporaryDirectory
            .appending(path: "qualification-enabled-\(UUID().uuidString)", directoryHint: .isDirectory)
        let recorderDirectory = supportDirectory
            .appending(path: "MacMediaPlayer", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: recorderDirectory,
            withIntermediateDirectories: true
        )
        let marker = recorderDirectory.appending(path: InternalQualificationRecorder.enableMarkerName)
        _ = FileManager.default.createFile(atPath: marker.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let recorder = try #require(InternalQualificationRecorder.enabledRecorder(
            applicationSupportDirectory: supportDirectory
        ))
        let (videoView, window) = makeVisiblePlaybackCanvas()
        defer { window.orderOut(nil) }
        let engine = LibMPVPlaybackEngine(
            videoView: videoView,
            qualificationRecorder: recorder
        )
        let eventRecorder = ContractEventRecorder(events: engine.events)
        let mediaURL = try makeRedMP4()
        defer { try? FileManager.default.removeItem(at: mediaURL) }
        let loadID = PlaybackLoadID(rawValue: 411)

        if hardware {
            await engine.load(LocalMedia(url: mediaURL), loadID: loadID)
        } else {
            await engine.loadUsingSoftwareDecoding(LocalMedia(url: mediaURL), loadID: loadID)
        }
        try await eventRecorder.waitForState(.playing, loadID: loadID)
        _ = try await eventRecorder.waitForVideoPresentationWithDimensions(loadID: loadID)
        await engine.seek(to: 1)
        try await eventRecorder.waitForPlaybackProgress(past: 1.3, loadID: loadID)
        await recorder.flush()

        let logURL = recorderDirectory.appending(path: InternalQualificationRecorder.logName)
        let log = try String(contentsOf: logURL, encoding: .utf8)
        let events = try QualificationEvent.read(log)
        #expect(events.first?.kind == "session_started")
        let load = events.filter { $0.loadID == loadID.rawValue }
        #expect(load.first?.kind == "load_requested")
        #expect(load.contains { $0.kind == "file_loaded" })
        #expect(load.contains { $0.kind == "first_frame_rendered" })
        let seek = try #require(load.firstIndex { $0.kind == "seek_requested" && $0.seekTargetSeconds == 1 })
        let afterSeek = load.dropFirst(seek + 1)
        let restart = try #require(afterSeek.first { $0.kind == "playback_restart" })
        #expect(restart.videoToolboxActive == hardware)
        #expect(afterSeek.contains { $0.kind == "steady_state_sample" && ($0.positionSeconds ?? 0) >= 1 })
        #expect(!log.contains(mediaURL.lastPathComponent))
        #expect(!log.contains(mediaURL.path))

        let frameURL = recorder.nextSubtitleFrameURL()
        #expect(frameURL.deletingLastPathComponent() == recorderDirectory)
        #expect(frameURL.lastPathComponent == "qualification-subtitle-frame-0001.png")
        recorder.recordSubtitleFrame(
            fileName: frameURL.lastPathComponent,
            capture: MPVClientScreenshotCapture(
                succeeded: true,
                loadID: loadID.rawValue,
                position: NSNumber(value: 1),
                monotonicMilliseconds: 321
            )
        )
        await recorder.flush()
        let updatedLog = try String(contentsOf: logURL, encoding: .utf8)
        let updatedEvents = try QualificationEvent.read(updatedLog)
        let frame = try #require(updatedEvents.first { $0.kind == "subtitle_frame_captured" })
        #expect(frame.succeeded == true)
        #expect(frame.fileName == frameURL.lastPathComponent)
        #expect(frame.loadID == loadID.rawValue)
        #expect(frame.positionSeconds == 1)
        #expect(frame.monotonicMilliseconds == 321)
        #expect(!updatedLog.contains(supportDirectory.path))
    }

    @Test("真实适配器将 libmpv 失败映射为稳定领域错误")
    func realAdapterMapsFailuresToDomainErrors() {
        #expect(LibMPVPlaybackEngine.failure(for: .unreadable) == .unreadable)
        #expect(LibMPVPlaybackEngine.failure(for: .unsupported) == .unsupported)
        #expect(LibMPVPlaybackEngine.failure(for: .corrupted) == .corrupted)
        #expect(LibMPVPlaybackEngine.failure(for: .decoderInitialization) == .decoderInitializationFailed)
        #expect(LibMPVPlaybackEngine.failure(for: .engineUnavailable) == .engineUnavailable)
    }

    @Test("真实适配器在交给 libmpv 前把不可读文件分类为无法读取")
    func realAdapterClassifiesUnreadableFileBeforeLoading() async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let media = PermissionMediaFixture(url: try makeWAV())
        defer { media.cleanup() }
        try media.revokeReadAccess()
        let loadID = PlaybackLoadID(rawValue: 16)

        await engine.load(LocalMedia(url: media.url), loadID: loadID)

        try await recorder.waitForState(.loading, loadID: loadID)
        try await recorder.waitForState(.failed(.unreadable), loadID: loadID)
    }

    @Test("可读容器含有未知视频编码时提示不支持")
    func realAdapterRejectsUnknownVideoCodec() async throws {
        let url = try makeEmbeddedSSAMKV()
        defer { try? FileManager.default.removeItem(at: url) }
        // 保留容器、字幕和轨道结构，只替换等长的视频编码标识。
        var bytes = try Data(contentsOf: url)
        let codec = try #require(bytes.range(of: Data("V_MPEG4/ISO/AVC".utf8)))
        bytes.replaceSubrange(codec, with: Data("V_TEST0/ZZZ/XXX".utf8))
        try bytes.write(to: url, options: .atomic)
        try await verifyOpeningFailure(.unsupported, for: url)
    }

    @Test("MP4 声明已知编码但构建不含相应解码器时提示不支持")
    func realAdapterRejectsCodecWithoutDecoder() async throws {
        let url = try makeRedMP4()
        defer { try? FileManager.default.removeItem(at: url) }
        // 只改 stsd 首条样本描述的类型。锁定的 FFmpeg 识别 AVS3，但没有 AVS3 解码器。
        var bytes = try Data(contentsOf: url)
        let stsd = try #require(bytes.range(of: Data("stsd".utf8)))
        let type = (stsd.upperBound + 12)..<(stsd.upperBound + 16)
        try #require(type.upperBound <= bytes.count && bytes[type] == Data("avc1".utf8))
        bytes.replaceSubrange(type, with: Data("avs3".utf8))
        try bytes.write(to: url, options: .atomic)
        try await verifyOpeningFailure(.unsupported, for: url)
    }

    @Test("可读的 MP4 轨道索引被清空时提示损坏")
    func realAdapterRejectsDamagedTrackIndex() async throws {
        let url = try makeRedMP4()
        defer { try? FileManager.default.removeItem(at: url) }
        // 保留 moov 的长度和类型，清空里面的轨道索引。
        var bytes = try Data(contentsOf: url)
        let moov = try #require(bytes.range(of: Data("moov".utf8)))
        let size = bytes[..<moov.lowerBound].suffix(4).reduce(0) { ($0 << 8) | Int($1) }
        try #require(size >= 8 && moov.upperBound + size - 8 <= bytes.count)
        bytes.resetBytes(in: moov.upperBound..<(moov.upperBound + size - 8))
        try bytes.write(to: url, options: .atomic)
        try await verifyOpeningFailure(.corrupted, for: url)
    }

    @Test("声明长度超过文件边界的 Matroska 即使有首帧也提示损坏")
    func realAdapterRejectsTruncatedMatroska() async throws {
        let url = try makeEmbeddedSSAMKV()
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = try Data(contentsOf: url)
        try bytes.prefix(bytes.count / 2).write(to: url, options: .atomic)
        try await verifyOpeningFailure(.corrupted, for: url)
    }

    @Test("Matroska 未声明段长度时仍可播放")
    func realAdapterAcceptsUnknownMatroskaLength() async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let url = try makeEmbeddedSSAMKV()
        defer { try? FileManager.default.removeItem(at: url) }
        var bytes = try Data(contentsOf: url)
        let segment = try #require(bytes.range(of: Data([0x18, 0x53, 0x80, 0x67])))
        let start = segment.upperBound
        try #require(bytes[start] == 0x01)
        bytes.replaceSubrange((start + 1)..<(start + 8), with: repeatElement(UInt8.max, count: 7))
        try bytes.write(to: url, options: .atomic)

        let id = PlaybackLoadID(rawValue: 35)
        await engine.load(LocalMedia(url: url), loadID: id)
        try await recorder.waitForPlaybackProgress(past: 0.3, loadID: id)
        try await recorder.expectNoFailure(loadID: id, during: .milliseconds(150))
    }

    @Test("从硬解视频切换到纯音频时不误报解码器初始化失败")
    func realAdapterDoesNotRetryHardwareForAudioOnlyReplacement() async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let video = try makeRedMP4()
        defer { try? FileManager.default.removeItem(at: video) }
        let audio = try makeWAV(sampleRate: 48_000, channels: 2)
        defer { try? FileManager.default.removeItem(at: audio) }

        let videoID = PlaybackLoadID(rawValue: 36)
        await engine.load(LocalMedia(url: video), loadID: videoID)
        try await recorder.waitForPlaybackProgress(past: 0.2, loadID: videoID)
        let audioID = PlaybackLoadID(rawValue: 37)
        await engine.load(LocalMedia(url: audio), loadID: audioID)
        try await recorder.waitForPlaybackProgress(past: 0.3, loadID: audioID)
        try await recorder.expectNoFailure(loadID: audioID, during: .milliseconds(200))
    }

    @Test("真实适配器在成功加载后仍识别被撤销权限的文件")
    func realAdapterClassifiesFileMadeUnreadableAfterLoading() async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let media = PermissionMediaFixture(url: try makeWAV())
        defer { media.cleanup() }
        let initialLoadID = PlaybackLoadID(rawValue: 17)
        let revokedLoadID = PlaybackLoadID(rawValue: 18)

        await engine.load(LocalMedia(url: media.url), loadID: initialLoadID)
        try await recorder.waitForState(.playing, loadID: initialLoadID)
        try media.revokeReadAccess()

        await engine.load(LocalMedia(url: media.url), loadID: revokedLoadID)

        try await recorder.waitForState(.loading, loadID: revokedLoadID)
        try await recorder.waitForState(.failed(.unreadable), loadID: revokedLoadID)
    }

    @Test("真实适配器接受由 ACL 授权读取的本地媒体")
    func realAdapterLoadsFileReadableThroughACL() async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let media = PermissionMediaFixture(url: try makeWAV())
        defer { media.cleanup() }
        try media.revokeReadAccess()
        try media.grantCurrentUserReadACL()
        let loadID = PlaybackLoadID(rawValue: 19)

        #expect(FileManager.default.isReadableFile(atPath: media.url.path))
        await engine.load(LocalMedia(url: media.url), loadID: loadID)

        try await recorder.waitForState(.playing, loadID: loadID)
        try await recorder.expectNoFailure(loadID: loadID, during: .milliseconds(150))
    }

    @Test("真实 libmpv 适配器履行基础 PlaybackEngine 契约")
    func realAdapterFulfillsBasicPlaybackContract() async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        let window = NSWindow(contentRect: videoView.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = videoView
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let mediaURL = try makeWAV()
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        try await verifyBasicPlaybackEngineContract(
            engine: engine,
            media: LocalMedia(url: mediaURL)
        )
    }

    @Test("真实引擎在硬解不可用时只重新加载一次并恢复播放")
    func realAdapterFulfillsSoftwareFallbackContract() async throws {
        // Y4M 原始视频可软件解码，锁定的硬解名单不含 rawvideo。
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).y4m")
        let log = url.appendingPathExtension("jsonl")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: log)
        }
        var data = Data("YUV4MPEG2 W16 H16 F10:1 Ip A1:1 C420jpeg\n".utf8)
        for _ in 0..<30 {
            data.appendASCII("FRAME\n")
            data.append(Data(repeating: 81, count: 16 * 16))
            data.append(Data(repeating: 90, count: 8 * 8))
            data.append(Data(repeating: 240, count: 8 * 8))
        }
        try data.write(to: url, options: .atomic)
        let (view, window) = makeVisiblePlaybackCanvas()
        defer { window.orderOut(nil) }
        let recorder = try InternalQualificationRecorder(fileURL: log)
        let engine = LibMPVPlaybackEngine(videoView: view, qualificationRecorder: recorder)
        try await verifySoftwareFallbackContract(engine: engine, media: LocalMedia(url: url))
        await recorder.flush()
        let events = try QualificationEvent.read(String(contentsOf: log, encoding: .utf8))
        let loads = events.filter { $0.kind == "load_requested" }
        try #require(loads.count == 2)
        let softwareID = try #require(loads.last?.loadID)
        #expect(loads.first?.loadID != softwareID)
        let retry = events.filter { $0.loadID == softwareID }
        #expect(retry.contains { $0.kind == "first_frame_rendered" })
        #expect(retry.contains { $0.kind == "playback_restart" && $0.videoToolboxActive == false })
    }

    @Test("真实音频自然结束会推进下一项，列表末尾停止后可原地重播")
    func advancesAndReplaysAfterNaturalEnd() async throws {
        let first = try makeWAV(durationSeconds: 1, sampleRate: 48_000)
        let second = try makeWAV(durationSeconds: 1, sampleRate: 48_000)
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let canvas = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let coordinator = PlaybackCoordinator(engine: LibMPVPlaybackEngine(videoView: canvas))
        await coordinator.open([LocalMedia(url: first), LocalMedia(url: second)])
        let advanced = try await waitUntilTestCondition(for: .seconds(4), pollingEvery: .milliseconds(20)) {
            coordinator.nowPlayingList.currentIndex == 1 && coordinator.state == .playing && coordinator.position > 0.1
        }
        try #require(advanced)
        let stopped = try await waitUntilTestCondition(for: .seconds(3), pollingEvery: .milliseconds(20)) {
            coordinator.state == .stopped
        }
        try #require(stopped)
        #expect(coordinator.position == coordinator.duration)
        #expect(coordinator.nowPlayingList.entries.map(\.isCompleted) == [true, true])

        await coordinator.togglePlayback()
        let replayed = try await waitUntilTestCondition(for: .seconds(3), pollingEvery: .milliseconds(20)) {
            coordinator.state == .playing && coordinator.position > 0.1 && coordinator.position < 0.9
        }
        #expect(replayed)
        #expect(coordinator.nowPlayingList.currentIndex == 1)
    }

    @Test("低音量整数音频保留测试音，静音时输出为零", arguments: [
        (0.015, false), (0.10, false), (0.125, false), (0.25, false), (0.10, true), (0.0, false)
    ])
    func lowVolumePCMOutput(volume: Double, muted: Bool) async throws {
        let input = try makeWAV(sampleRate: 48_000, toneHz: 1_000)
        let output = input.appendingPathExtension("out.wav")
        let sampleCount = 12_000
        defer {
            try? FileManager.default.removeItem(at: input)
            try? FileManager.default.removeItem(at: output)
        }
        let canvas = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        do {
            let client = MPVClient(videoView: canvas, audioOutputFile: output)
            defer { client.shutdown() }
            client.setPlayerVolume(volume)
            client.setMuted(muted)
            client.load(input, loadID: 22)
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                if let size = try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                   size >= sampleCount * MemoryLayout<Float>.size { break }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        let file = try AVAudioFile(forReading: output)
        let buffer = try #require(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(sampleCount)
        ))
        try file.read(into: buffer)
        try #require(buffer.frameLength == buffer.frameCapacity)
        let rms = try withExtendedLifetime(buffer) {
            let samples = try #require(buffer.floatChannelData?[0])
            let frames = UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))
            return sqrt(frames.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(frames.count))
        }
        // 输入振幅为满量程的四分之一。对照音量曲线，同时排除底噪和未衰减的信号。
        let expected = muted ? 0 : (0.25 / sqrt(2)) * pow(volume, 3)
        #expect(abs(rms - expected) <= 0.03 * expected)
    }

    @Test("纯音频在 48 kHz 单声道和双声道下均能持续推进", arguments: [UInt16(1), UInt16(2)])
    func audioOutputAdvancesWithoutSeeking(channels: UInt16) async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let url = try makeWAV(durationSeconds: 4, sampleRate: 48_000, channels: channels)
        defer { try? FileManager.default.removeItem(at: url) }
        let loadID = PlaybackLoadID(rawValue: 21)

        await engine.load(LocalMedia(url: url), loadID: loadID)
        try await recorder.waitForState(.playing, loadID: loadID)
        // 输出设备可能在首次播放状态通知之后才初始化失败。
        try await recorder.waitForPlaybackProgress(past: 0.5, loadID: loadID)
        try await recorder.expectNoFailure(loadID: loadID, during: .milliseconds(150))
    }

    @Test("真实适配器在文件就绪后兑现紧随加载的续播位置")
    func realAdapterAppliesSeekRequestedImmediatelyAfterLoad() async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let mediaURL = try makeWAV(durationSeconds: 60)
        defer { try? FileManager.default.removeItem(at: mediaURL) }
        let loadID = PlaybackLoadID(rawValue: 20)

        await engine.load(LocalMedia(url: mediaURL), loadID: loadID)
        await engine.seek(to: 30)

        try await recorder.waitForState(.playing, loadID: loadID)
        try await recorder.waitForPosition(30, loadID: loadID)
    }

    @Test("同一视频转为软件解码后，首次定位进度就带有可用的总时长")
    func softwareReloadIncludesDurationAtFirstProgress() async throws {
        let canvas = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: canvas)
        let recorder = ContractEventRecorder(events: engine.events)
        let url = try makeSeekVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        let media = LocalMedia(url: url)
        let original = PlaybackLoadID(rawValue: 61)
        let retry = PlaybackLoadID(rawValue: 62)
        await engine.load(media, loadID: original)
        try await recorder.waitForState(.playing, loadID: original)

        await engine.loadUsingSoftwareDecoding(media, loadID: retry)
        await engine.seek(to: 3.25)
        try await recorder.waitForPosition(3.25, loadID: retry)
        // 测试片的视频轨有 6 秒，包含音轨的完整时长为 10 秒。
        #expect(recorder.durationAtFirstProgress(loadID: retry) == 10)
    }

    @Test("真实 libmpv 适配器可显式使用软件解码加载视频")
    func realAdapterLoadsVideoUsingSoftwareDecoding() async throws {
        try await verifyVideoLoad(loadID: PlaybackLoadID(rawValue: 17)) { engine, media, loadID in
            await engine.loadUsingSoftwareDecoding(media, loadID: loadID)
        }
    }

    private final class DelayedDrawingContext: NSOpenGLContext {
        private let delayLock = NSLock()
        private var pending = false

        var isDelayPending: Bool { delayLock.withLock { pending } }

        func delayNextFrame() {
            delayLock.withLock { pending = true }
        }

        override func makeCurrentContext() {
            super.makeCurrentContext()
            let shouldDelay = delayLock.withLock {
                defer { pending = false }
                return pending
            }
            // 模拟一次绘制资源争用，时间略长于 30 帧/秒素材的两个帧间隔。
            if shouldDelay { Thread.sleep(forTimeInterval: 0.068) }
        }
    }

    @Test("软件解码时一次短暂的绘制延迟不应丢失下一帧")
    func softwarePlaybackAbsorbsDrawingDelay() async throws {
        let canvas = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let format = try #require(canvas.pixelFormat)
        let context = try #require(DelayedDrawingContext(format: format, share: nil))
        canvas.openGLContext = context
        let log = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: log) }
        let evidence = try InternalQualificationRecorder(fileURL: log)
        let engine = LibMPVPlaybackEngine(videoView: canvas, qualificationRecorder: evidence)
        let events = ContractEventRecorder(events: engine.events)
        let url = try makeRedMP4()
        defer { try? FileManager.default.removeItem(at: url) }
        let id = PlaybackLoadID(rawValue: 63)
        await engine.loadUsingSoftwareDecoding(LocalMedia(url: url), loadID: id)
        try await events.waitForPlaybackProgress(past: 0.5, loadID: id)
        context.delayNextFrame()
        try await events.waitForPlaybackProgress(past: 1.5, loadID: id)
        #expect(!context.isDelayPending)
        await evidence.flush()
        let samples = try QualificationEvent.read(String(contentsOf: log, encoding: .utf8))
            .filter { $0.loadID == id.rawValue && $0.kind == "steady_state_sample" }
        let before = try #require(samples.last { ($0.positionSeconds ?? 0) <= 0.5 }?.outputDroppedFrames)
        let after = try #require(samples.last { ($0.positionSeconds ?? 0) > 1.25 }?.outputDroppedFrames)
        #expect(before >= 0)
        #expect(after == before)
    }

    @Test("真实适配器通过 VideoToolbox 硬件解码加载视频")
    func realAdapterLoadsVideoUsingVideoToolboxHardwareDecoding() async throws {
        try await verifyVideoLoad(loadID: PlaybackLoadID(rawValue: 18)) { engine, media, loadID in
            await engine.load(media, loadID: loadID)
        }
    }

    @Test("首次定时刷新前暂停也要报告已经播过的位置")
    func earlyPausePublishesFinalPosition() async throws {
        let canvas = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: canvas)
        let recorder = ContractEventRecorder(events: engine.events)
        let url = try makeRedMP4()
        defer { try? FileManager.default.removeItem(at: url) }
        let id = PlaybackLoadID(rawValue: 64)
        await engine.loadUsingSoftwareDecoding(LocalMedia(url: url), loadID: id)
        let minimumProgress: TimeInterval = 0.1
        try await recorder.waitForPosition(0, loadID: id, tolerance: minimumProgress)

        // 让 30 fps 的片段播放约四帧，在普通进度报告的 250 毫秒间隔内暂停。
        try await Task.sleep(for: .milliseconds(135))
        let request = recorder.eventMark()
        await engine.pause()
        let paused = try await recorder.waitForState(.paused, loadID: id, after: request)

        // 只比较请求前和确认暂停时的进度，排除更早的定时刷新及暂停后的迟到事件。
        let before = try #require(recorder.latestPosition(loadID: id, through: request))
        let atPause = try #require(recorder.latestPosition(loadID: id, through: paused))
        #expect(atPause > before)
        #expect(atPause >= minimumProgress)
    }

    @Test("暂停期间快速连续拖动后，时间轴最终报告最后一次定位的位置")
    func pausedScrubReportsFinalPosition() async throws {
        let (videoView, window) = makeVisiblePlaybackCanvas()
        defer { window.orderOut(nil) }
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let url = try makeSeekVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        let id = PlaybackLoadID(rawValue: 53)
        await engine.load(LocalMedia(url: url), loadID: id)
        try await recorder.waitForState(.playing, loadID: id)
        try await expectRedCenterPixel(in: videoView)
        await engine.pause()
        try await recorder.waitForState(.paused, loadID: id)

        // 片源为每秒 12 帧。以半帧为容差，确保前一次定位的回报无法满足末次目标。
        let paused = recorder.eventMark()
        for frame in (12...60).reversed() {
            await engine.seek(to: Double(frame) / 12)
            try await Task.sleep(for: .milliseconds(6))
        }
        try await recorder.waitForPosition(1, loadID: id, after: paused, tolerance: 1.0 / 24)
        #expect(!recorder.hasState(.playing, loadID: id, after: paused))
    }

    @Test("单个 GOP 内前后精确定位显示目标颜色，保持暂停且无硬解回退")
    func realAdapterSeeksToCorrectFramesInsideGOP() async throws {
        let (videoView, window) = makeVisiblePlaybackCanvas()
        defer { window.orderOut(nil) }
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let url = try makeSeekVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        let id = PlaybackLoadID(rawValue: 38)
        await engine.load(LocalMedia(url: url), loadID: id)
        try await recorder.waitForState(.playing, loadID: id)
        try await expectRedCenterPixel(in: videoView)
        await engine.pause()
        try await recorder.waitForState(.paused, loadID: id)

        // 仅起点有关键帧。前两秒红色，随后两秒蓝色，末两秒绿色。
        // 6 秒至 10 秒仅有音频，此时应保留最后一张绿色画面。
        let paused = recorder.eventMark()
        for (position, channel) in [(8.5, 1), (2.5, 2), (5.5, 1), (1.0, 0)] {
            await engine.seek(to: position)
            try await recorder.waitForPosition(position, loadID: id)
            let deadline = ContinuousClock.now + .seconds(2)
            var matches = false
            while ContinuousClock.now < deadline {
                let pixel = centerPixel(in: videoView, buffer: GLenum(GL_FRONT))
                if pixel[channel] > 160 && pixel[(channel + 1) % 3] < 80 && pixel[(channel + 2) % 3] < 80 {
                    matches = true
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(matches, "未显示 \(position) 秒的目标画面")
        }
        #expect(!recorder.hasState(.playing, loadID: id, after: paused))
        try await recorder.expectNoFailure(loadID: id, during: .milliseconds(150))
    }

    @Test("真实适配器在加载期间释放后结束事件流")
    func realAdapterFinishesEventsWhenReleasedDuringActiveLoad() async throws {
        let mediaURL = try makeRedMP4()
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        for iteration in 0..<10 {
            let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            var engine: LibMPVPlaybackEngine? = LibMPVPlaybackEngine(videoView: videoView)
            let events = try #require(engine?.events)
            let recorder = ContractEventRecorder(events: events)
            let loadID = PlaybackLoadID(rawValue: UInt64(100 + iteration))

            await engine?.load(LocalMedia(url: mediaURL), loadID: loadID)
            try await recorder.waitForState(.loading, loadID: loadID)
            engine = nil

            try await recorder.waitForCompletion()
        }
    }

    @Test("真实 libmpv 适配器把首帧输出到 AppKit 画布")
    func realAdapterRendersFirstFrameToAppKitCanvas() async throws {
        let (videoView, window) = makeVisiblePlaybackCanvas()
        defer { window.orderOut(nil) }
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let mediaURL = try makeRedMP4()
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        let loadID = PlaybackLoadID(rawValue: 1)
        await engine.loadUsingSoftwareDecoding(
            LocalMedia(url: mediaURL),
            loadID: loadID
        )
        try await recorder.waitForState(.playing, loadID: loadID)
        _ = try await recorder.waitForVideoPresentationWithDimensions(loadID: loadID)
        try await expectRedCenterPixel(in: videoView)
    }

    @Test("真实适配器用新加载取消被替换的旧加载")
    func realAdapterCancelsReplacedLoad() async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let availableURL = try makeWAV()
        defer { try? FileManager.default.removeItem(at: availableURL) }

        try await verifyLoadReplacementContract(
            engine: engine,
            interruptedMedia: LocalMedia(url: availableURL),
            replacementMedia: LocalMedia(url: availableURL)
        )
    }

    @Test("真实适配器发布领域轨道目录并支持音轨与外部字幕选择")
    func realAdapterFulfillsTrackSelectionContract() async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let mediaURL = try makeWAV()
        let subtitleURL = FileManager.default.temporaryDirectory
            .appending(path: "external-subtitle-\(UUID().uuidString).srt")
        try "1\n00:00:00,000 --> 00:00:01,000\n测试字幕\n".write(
            to: subtitleURL,
            atomically: true,
            encoding: .utf8
        )
        defer {
            try? FileManager.default.removeItem(at: mediaURL)
            try? FileManager.default.removeItem(at: subtitleURL)
        }
        let loadID = PlaybackLoadID(rawValue: 73)
        await engine.load(LocalMedia(url: mediaURL), loadID: loadID)
        let catalog = try await recorder.waitForTrackCatalog(loadID: loadID)
        let audioTrack = try #require(catalog.audioTracks.first)
        let catalogCountBeforeExternalSubtitle = recorder.trackCatalogCount(loadID: loadID)

        #expect(await engine.selectAudioTrack(audioTrack.id))
        #expect(await engine.selectSubtitle(.off))
        let result = await engine.loadExternalSubtitle(LocalExternalSubtitle(url: subtitleURL))
        guard case .loaded = result else {
            Issue.record("有效外部字幕本应成功加载，实际为 \(result)")
            return
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(recorder.trackCatalogCount(loadID: loadID) == catalogCountBeforeExternalSubtitle)
    }

    @Test("重启资格记录器后不覆盖已有的字幕帧")
    func subtitleFramesSurviveRecorderRestart() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "subtitle-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appending(path: InternalQualificationRecorder.logName)
        let previous = try InternalQualificationRecorder(fileURL: log).nextSubtitleFrameURL()
        try Data([42]).write(to: previous)
        let next = try InternalQualificationRecorder(fileURL: log).nextSubtitleFrameURL()
        #expect(next != previous)
    }

    @Test("播放或暂停选轨后立即定位或关闭字幕，不保存已失效的画面", arguments: [true, false], [true, false])
    func pendingSubtitleFrameIsInvalidated(seek: Bool, paused: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "subtitle-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appending(path: InternalQualificationRecorder.logName)
        let evidence = try InternalQualificationRecorder(fileURL: log)
        let (view, window) = makeVisiblePlaybackCanvas()
        defer { window.orderOut(nil) }
        let engine = LibMPVPlaybackEngine(videoView: view, qualificationRecorder: evidence)
        let recorder = ContractEventRecorder(events: engine.events)
        let url = try makeEmbeddedSSAMKV()
        defer { try? FileManager.default.removeItem(at: url) }
        let id = PlaybackLoadID(rawValue: 76)
        await engine.load(LocalMedia(url: url), loadID: id)
        try await recorder.waitForState(.playing, loadID: id)
        let catalog = try await recorder.waitForTrackCatalog(loadID: id)
        let track = try #require(catalog.embeddedSubtitleTracks.first)
        if paused {
            await engine.pause()
            try await recorder.waitForState(.paused, loadID: id)
        }
        #expect(await engine.selectSubtitle(.embedded(track.id)))
        if seek {
            await engine.seek(to: 2)
        } else {
            #expect(await engine.selectSubtitle(.off))
        }
        await evidence.flush()
        let events = try QualificationEvent.read(String(contentsOf: log, encoding: .utf8))
        let frame = try #require(events.first { $0.kind == "subtitle_frame_captured" })
        #expect(frame.loadID == id.rawValue)
        #expect(frame.succeeded == false)
        #expect(frame.positionSeconds == nil)
        let saved = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(!saved.contains { $0.hasSuffix(".png") })
    }

    @Test("主线程被系统面板占用时，视频仍能向可见画布提交首帧并继续换帧")
    func videoRendersWhileMainThreadIsBusy() async throws {
        let (canvas, window) = makeVisiblePlaybackCanvas()
        defer { window.orderOut(nil) }
        // 等窗口完成首次显示。面板打开时，播放器已经拥有可用的双缓冲画布。
        let deadline = ContinuousClock.now + .seconds(1)
        while centerPixel(in: canvas, buffer: GLenum(GL_FRONT))[3] == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(centerPixel(in: canvas, buffer: GLenum(GL_FRONT))[3] == 255)
        try verifyFramesWithoutMainLoop(in: canvas)
    }

    private func verifyFramesWithoutMainLoop(in canvas: PlaybackCanvasView) throws {
        let url = try makeSeekVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        let client = MPVClient(videoView: canvas)
        defer { client.shutdown() }
        client.setMuted(true)
        client.load(url, loadID: 95)
        // 暂时不让主线程处理事件，模拟系统面板接管窗口。检查首帧和两秒后自然出现的蓝色画面。
        let start = ContinuousClock.now
        for (channel, timeout) in [(0, 1), (2, 3)] {
            var pixel: [UInt8]
            repeat {
                Thread.sleep(forTimeInterval: 0.02)
                pixel = centerPixel(in: canvas, buffer: GLenum(GL_FRONT))
                if pixel[channel] > 160 { break }
            } while ContinuousClock.now - start < .seconds(timeout)
            try #require(pixel[channel] > 160 && pixel[(channel + 1) % 3] < 80 && pixel[(channel + 2) % 3] < 80,
                         "未显示预期画面，中央像素为 \(pixel)")
        }
    }

    @Test("暂停时切换两条已开始的内嵌字幕，画布须立即呈现新轨且保持暂停")
    func switchingPausedSubtitleTracksRepaintsCurrentFrame() async throws {
        let (canvas, window) = makeVisiblePlaybackCanvas()
        defer { window.orderOut(nil) }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appending(path: InternalQualificationRecorder.logName)
        let evidence = try InternalQualificationRecorder(fileURL: log)
        let engine = LibMPVPlaybackEngine(videoView: canvas, qualificationRecorder: evidence)
        let recorder = ContractEventRecorder(events: engine.events)
        let url = try makeTwoSubtitleTracks()
        defer { try? FileManager.default.removeItem(at: url) }
        let id = PlaybackLoadID(rawValue: 94)
        await engine.load(LocalMedia(url: url), loadID: id)
        try await recorder.waitForState(.playing, loadID: id)
        let tracks = try await recorder.waitForTrackCatalog(loadID: id).embeddedSubtitleTracks
        try #require(tracks.count == 2)
        await engine.pause()
        try await recorder.waitForState(.paused, loadID: id)
        let paused = recorder.eventMark()
        await engine.seek(to: 2)
        try await recorder.waitForPosition(2, loadID: id, after: paused, tolerance: 0.05)
        // 片源为纯黑，第一轨为黄色，第二轨为白色。字幕从 0.5 秒开始，跨过定位点。
        for _ in 0..<3 {
            for (index, track) in tracks.enumerated() {
                try #require(await engine.selectSubtitle(.embedded(track.id)))
                await evidence.flush()
                let count = pixelCount(in: canvas) { red, green, blue in
                    index == 0 ? red > 180 && green > 180 && blue < 80 : isBrightNeutral(red, green, blue)
                }
                #expect(count > 100)
                let position = try #require(recorder.latestPosition(loadID: id))
                #expect(abs(position - 2) < 1.0 / 24)
            }
        }
        let events = try QualificationEvent.read(String(contentsOf: log, encoding: .utf8))
        let frames = events.filter { $0.kind == "subtitle_frame_captured" }
        #expect(frames.count == 6)
        for frame in frames {
            #expect(frame.succeeded == true)
            #expect(abs((frame.positionSeconds ?? 0) - 2) < 1.0 / 24)
        }
        // 在没有字幕的时间点选轨，再立即定位。补读不能把用户送回旧位置。
        let before = recorder.eventMark()
        await engine.seek(to: 0.25)
        try await recorder.waitForPosition(0.25, loadID: id, after: before, tolerance: 1.0 / 24)
        try #require(await engine.selectSubtitle(.embedded(tracks[0].id)))
        await engine.seek(to: 3)
        try await recorder.waitForPosition(3, loadID: id, after: before, tolerance: 1.0 / 24)
        await evidence.flush()
        let finalPosition = try #require(recorder.latestPosition(loadID: id))
        #expect(abs(finalPosition - 3) < 1.0 / 24)
        #expect(!recorder.hasState(.playing, loadID: id, after: paused))
    }

    enum SubtitleExample: String, CaseIterable {
        case mp4 = "MP4"
        case bitmap = "PGS"
        case text = "SRT"
    }

    @Test("回拖并暂停后，所选的内嵌字幕出现并保留在画布上", arguments: SubtitleExample.allCases)
    func pausedSubtitleAfterBackwardSeek(example: SubtitleExample) async throws {
        let (canvas, window) = makeVisiblePlaybackCanvas()
        defer { window.orderOut(nil) }
        let (url, title, target): (URL, String?, TimeInterval)
        switch example {
        case .mp4:
            (url, title, target) = (try makeTextMP4(), nil, 1.541259)
        case .bitmap, .text:
            (url, title, target) = (try makeBitmapAndTextMKV(), example.rawValue, 2.021)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = LibMPVPlaybackEngine(videoView: canvas)
        let recorder = ContractEventRecorder(events: engine.events)
        let id = PlaybackLoadID(rawValue: 96)
        await engine.load(LocalMedia(url: url), loadID: id)
        try await recorder.waitForState(.playing, loadID: id)
        let catalog = try await recorder.waitForTrackCatalog(loadID: id)
        let track = try #require(catalog.embeddedSubtitleTracks.first { title == nil || $0.title == title })
        await engine.pause()
        try await recorder.waitForState(.paused, loadID: id)
        let paused = recorder.eventMark()
        try #require(await engine.selectSubtitle(.off))
        await engine.seek(to: 3.1)
        try await recorder.waitForPosition(3.1, loadID: id, after: paused, tolerance: 1.0 / 24)
        let mark = recorder.eventMark()
        for step in 0...16 {
            await engine.seek(to: target + Double(16 - step) * 0.04)
        }
        try await recorder.waitForPosition(target, loadID: id, after: mark, tolerance: 0.02)
        // 两份自制黑片上只有 PGS 会出现红色矩形，文字轨应恰好显示两行白字。
        func matchesSubtitle(visible: Bool) -> Bool {
            if example == .bitmap {
                return matchesRedSubtitleRectangle(in: canvas, visible: visible)
            }
            return whiteTextLineCount(in: canvas) == (visible ? 2 : 0)
        }
        // 关闭后重新定位到同一帧再选轨，区分旧帧残留和真正的重新显示。
        for attempt in 0..<4 {
            if attempt > 0 {
                let before = recorder.eventMark()
                await engine.seek(to: target)
                try await recorder.waitForPosition(target, loadID: id, after: before, tolerance: 0.02)
            }
            let hidden = try await waitUntilTestCondition(for: .milliseconds(500), pollingEvery: .milliseconds(20)) {
                matchesSubtitle(visible: false)
            }
            try #require(hidden)
            try #require(await engine.selectSubtitle(.embedded(track.id)))
            let visible = try await waitUntilTestCondition(for: .milliseconds(500), pollingEvery: .milliseconds(20)) {
                matchesSubtitle(visible: true)
            }
            try #require(visible)
            try await Task.sleep(for: .milliseconds(500))
            #expect(matchesSubtitle(visible: true))
            let position = try #require(recorder.latestPosition(loadID: id))
            #expect(abs(position - target) < 1.0 / 24)
            try #require(await engine.selectSubtitle(.off))
        }
        #expect(!recorder.hasState(.playing, loadID: id, after: paused))
    }

    @Test("已选择的内嵌 SSA 字幕同时出现在画布和启用的资格截图中", arguments: [false, true])
    func realAdapterRendersSelectedEmbeddedSSASubtitleToAppKitCanvas(recording: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "subtitle-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appending(path: InternalQualificationRecorder.logName)
        let evidence = recording ? try InternalQualificationRecorder(fileURL: log) : nil
        let (videoView, window) = makeVisiblePlaybackCanvas()
        let engine = LibMPVPlaybackEngine(videoView: videoView, qualificationRecorder: evidence)
        let recorder = ContractEventRecorder(events: engine.events)
        let mediaURL = try makeEmbeddedSSAMKV()
        defer {
            window.orderOut(nil)
            try? FileManager.default.removeItem(at: mediaURL)
        }
        let loadID = PlaybackLoadID(rawValue: 75)

        await engine.load(LocalMedia(url: mediaURL), loadID: loadID)
        try await recorder.waitForState(.playing, loadID: loadID)
        let catalog = try await recorder.waitForTrackCatalog(loadID: loadID)
        let subtitleTrack = try #require(catalog.embeddedSubtitleTracks.first)
        await engine.seek(to: 1)
        await engine.pause()
        try await recorder.waitForState(.paused, loadID: loadID)
        let brightPixelBaseline = brightNeutralPixelCount(in: videoView)

        #expect(await engine.selectSubtitle(.embedded(subtitleTrack.id)))
        try await expectBrightSubtitlePixel(in: videoView, exceeding: brightPixelBaseline)
        guard let evidence else {
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
            return
        }
        await evidence.flush()
        let events = try QualificationEvent.read(String(contentsOf: log, encoding: .utf8))
        let frames = events.filter { $0.kind == "subtitle_frame_captured" }
        try #require(frames.count == 1)
        let capture = frames[0]
        #expect(capture.loadID == loadID.rawValue)
        #expect(abs((capture.positionSeconds ?? 0) - 1) < 0.1)
        try #require(capture.succeeded == true)
        let name = try #require(capture.fileName)
        let url = directory.appending(path: name)
        let png = try Data(contentsOf: url)
        let image = try #require(NSBitmapImageRep(data: png))
        let size = videoView.convertToBacking(videoView.bounds).size
        try #require(image.pixelsWide == Int(size.width) && image.pixelsHigh == Int(size.height))
        let bytes = try #require(image.bitmapData)
        try #require(image.bitsPerSample == 8 && image.samplesPerPixel >= 3 && !image.isPlanar)
        let counts = (0..<image.pixelsHigh).map { row in
            let base = bytes.advanced(by: row * image.bytesPerRow)
            return (0..<image.pixelsWide).count { column in
                let pixel = base.advanced(by: column * image.samplesPerPixel)
                return isBrightNeutral(pixel[0], pixel[1], pixel[2])
            }
        }
        // 测试字幕在画布下半部，倒置的帧或仅保留背景的帧都不能用作验收证据。
        let mid = image.pixelsHigh / 2
        #expect(counts.suffix(from: mid).reduce(0, +) > counts.prefix(mid).reduce(0, +) + 100)
    }

    @Test("窗口先显示或稍后显示时，带 PNG 封面的音频均能推进并显示封面", arguments: [false, true])
    func realAdapterDisplaysEmbeddedCover(delayedWindow: Bool) async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let window = NSWindow(contentRect: videoView.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        if !delayedWindow {
            window.contentView = videoView
            window.orderFront(nil)
        }
        defer { window.orderOut(nil) }
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let url = try makeAudioWithRedCover()
        defer { try? FileManager.default.removeItem(at: url) }
        let id = PlaybackLoadID(rawValue: 92)

        await engine.load(LocalMedia(url: url), loadID: id)
        let presentation = try await recorder.waitForMediaPresentation(loadID: id)
        #expect(presentation.kind == .audio)
        #expect(presentation.hasArtwork)
        try await recorder.waitForPlaybackProgress(past: 0.3, loadID: id)
        if delayedWindow {
            // 封面只有一帧。窗口还没装入画布时已开始播放，挂接后也要呈现这一帧。
            window.contentView = videoView
            window.orderFront(nil)
        }
        try await expectRedCenterPixel(in: videoView)
        try await recorder.expectNoFailure(loadID: id, during: .milliseconds(150))
    }

    @Test("真实适配器区分无标题音频和带有真实曲名的音频")
    func realAdapterDoesNotSynthesizeAudioTitle() async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let url = try makeWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        let id = PlaybackLoadID(rawValue: 93)
        await engine.load(LocalMedia(url: url), loadID: id)
        let presentation = try await recorder.waitForMediaPresentation(loadID: id)
        #expect(presentation.kind == .audio)
        #expect(presentation.title.isEmpty)
    }

    @Test("真实适配器发布音频标题与基础元数据并标记封面可用性")
    func realAdapterPublishesAudioPresentation() async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let mediaURL = try makeTaggedSilentWAV()
        defer { try? FileManager.default.removeItem(at: mediaURL) }
        let loadID = PlaybackLoadID(rawValue: 91)

        await engine.load(LocalMedia(url: mediaURL), loadID: loadID)
        let presentation = try await recorder.waitForMediaPresentation(loadID: loadID)

        #expect(presentation.kind == .audio)
        #expect(presentation.title == "夜航")
        #expect(presentation.artist == "测试艺人")
        #expect(presentation.album == "测试专辑")
        #expect(!presentation.hasArtwork)
    }

    private func verifyOpeningFailure(_ failure: PlaybackFailure, for url: URL) async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let failedID = PlaybackLoadID(rawValue: 31)
        await engine.load(LocalMedia(url: url), loadID: failedID)
        try await recorder.waitForState(.failed(failure), loadID: failedID)
        #expect(!recorder.hasState(.playing, loadID: failedID))

        let valid = try makeRedMP4()
        defer { try? FileManager.default.removeItem(at: valid) }
        let recoveredID = PlaybackLoadID(rawValue: 32)
        await engine.load(LocalMedia(url: valid), loadID: recoveredID)
        try await recorder.waitForPlaybackProgress(past: 0.3, loadID: recoveredID)
        try await recorder.expectNoFailure(loadID: recoveredID, during: .milliseconds(150))
    }

    private func verifyVideoLoad(
        loadID: PlaybackLoadID,
        load: (LibMPVPlaybackEngine, LocalMedia, PlaybackLoadID) async -> Void
    ) async throws {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let engine = LibMPVPlaybackEngine(videoView: videoView)
        let recorder = ContractEventRecorder(events: engine.events)
        let mediaURL = try makeRedMP4()
        defer { try? FileManager.default.removeItem(at: mediaURL) }

        await load(engine, LocalMedia(url: mediaURL), loadID)

        try await recorder.waitForState(.playing, loadID: loadID)
        let presentation = try await recorder.waitForVideoPresentationWithDimensions(loadID: loadID)
        #expect(presentation.kind == .video)
        #expect(presentation.videoDimensions == VideoDimensions(width: 64, height: 64))
        try await recorder.expectNoFailure(loadID: loadID, during: .milliseconds(150))

        await engine.stop()
        try await recorder.waitForState(.stopped, loadID: loadID)
    }

    private func makeVisiblePlaybackCanvas() -> (PlaybackCanvasView, NSWindow) {
        let videoView = PlaybackCanvasView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let window = NSWindow(
            contentRect: videoView.bounds,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = videoView
        window.orderFront(nil)
        return (videoView, window)
    }

    private func makeWAV(
        durationSeconds: UInt32 = 2,
        sampleRate: UInt32 = 8_000,
        channels: UInt16 = 1,
        toneHz: Double? = nil
    ) throws -> URL {
        let blockAlign = channels * 2
        let byteRate = sampleRate * UInt32(blockAlign)
        let dataSize = byteRate * durationSeconds
        var data = Data()
        data.appendASCII("RIFF")
        data.appendLittleEndian(36 + dataSize)
        data.appendASCII("WAVEfmt ")
        data.appendLittleEndian(UInt32(16))
        data.appendLittleEndian(UInt16(1))
        data.appendLittleEndian(channels)
        data.appendLittleEndian(sampleRate)
        data.appendLittleEndian(byteRate)
        data.appendLittleEndian(blockAlign)
        data.appendLittleEndian(UInt16(16))
        data.appendASCII("data")
        data.appendLittleEndian(dataSize)
        if let toneHz {
            for frame in 0..<(durationSeconds * sampleRate) {
                let sample = Int16(8_192 * sin(2 * .pi * toneHz * Double(frame) / Double(sampleRate)))
                for _ in 0..<channels { data.appendLittleEndian(sample) }
            }
        } else {
            data.append(Data(repeating: 0, count: Int(dataSize)))
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-contract-\(UUID().uuidString).wav")
        try data.write(to: url, options: .atomic)
        return url
    }

    private func expectRedCenterPixel(in videoView: PlaybackCanvasView) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let pixel = centerPixel(in: videoView, buffer: GLenum(GL_FRONT))
            if pixel[0] > 127 && pixel[1] < 80 && pixel[2] < 80 {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("等待真实 libmpv 首帧超时")
    }

    private func expectBrightSubtitlePixel(
        in videoView: PlaybackCanvasView,
        exceeding baseline: Int
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let brightPixelCount = brightNeutralPixelCount(in: videoView)
            if brightPixelCount > baseline + 100 {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("已选择的 SSA 字幕没有渲染到真实 AppKit 画布")
    }

    private func matchesRedSubtitleRectangle(in view: PlaybackCanvasView, visible: Bool) -> Bool {
        // PGS 原点在左上角，前缓冲区原点在左下角。留出两点的边界容差。
        let box = CGRect(x: 112, y: 180 - 124 - 24, width: 96, height: 24)
        let inner = view.convertToBacking(box.insetBy(dx: 2, dy: 2))
        let outer = view.convertToBacking(box.insetBy(dx: -2, dy: -2))
        let frame = view.convertToBacking(view.bounds)
        let pixels = readPixels(in: view, rect: frame, buffer: GLenum(GL_FRONT))
        var inside = 0
        for i in stride(from: 0, to: pixels.count, by: 4)
        where pixels[i] > 160 && pixels[i + 1] < 85 && pixels[i + 2] < 85 {
            let point = CGPoint(x: i / 4 % Int(frame.width), y: i / 4 / Int(frame.width))
            guard visible && outer.contains(point) else { return false }
            if inner.contains(point) { inside += 1 }
        }
        return !visible || inside == Int(inner.width * inner.height)
    }

    // 黑片中只有字幕含白色像素。按连续的亮行分组，避免只渲染了一行也通过检查。
    private func whiteTextLineCount(in view: PlaybackCanvasView) -> Int {
        let rect = view.convertToBacking(view.bounds)
        let pixels = readPixels(in: view, rect: rect, buffer: GLenum(GL_FRONT))
        let rowBytes = Int(rect.width) * 4
        var lines = 0
        var insideText = false
        for row in stride(from: 0, to: pixels.count / 2, by: rowBytes) {
            var i = row
            while i < row + rowBytes && !isBrightNeutral(pixels[i], pixels[i + 1], pixels[i + 2]) {
                i += 4
            }
            let hasText = i < row + rowBytes
            if hasText && !insideText { lines += 1 }
            insideText = hasText
        }
        return lines
    }

    private func isBrightNeutral(_ red: UInt8, _ green: UInt8, _ blue: UInt8) -> Bool {
        red > 180 && green > 180 && blue > 180
    }

    private func brightNeutralPixelCount(in view: PlaybackCanvasView) -> Int {
        pixelCount(in: view, matching: isBrightNeutral)
    }

    private func pixelCount(
        in view: PlaybackCanvasView, matching matches: (UInt8, UInt8, UInt8) -> Bool
    ) -> Int {
        let pixels = readPixels(in: view, rect: view.convertToBacking(view.bounds), buffer: GLenum(GL_FRONT))
        return stride(from: 0, to: pixels.count, by: 4).count { index in
            matches(pixels[index], pixels[index + 1], pixels[index + 2])
        }
    }

    private func centerPixel(in view: PlaybackCanvasView, buffer: GLenum) -> [UInt8] {
        let size = view.convertToBacking(view.bounds).size
        let center = CGRect(x: size.width / 2, y: size.height / 2, width: 1, height: 1)
        return readPixels(in: view, rect: center, buffer: buffer)
    }

    private func readPixels(in view: PlaybackCanvasView, rect: CGRect, buffer: GLenum) -> [UInt8] {
        let width = Int(rect.width)
        let height = Int(rect.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        PlaybackWithCurrentContext(view.openGLContext) {
            glReadBuffer(buffer)
            glReadPixels(
                GLint(rect.minX), GLint(rect.minY), GLsizei(width), GLsizei(height),
                GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), &pixels
            )
        }
        return pixels
    }

    // 4 秒 8 kHz 单声道静音 FLAC，内嵌一张 128 × 128 的纯红 PNG 前封面。
    private func makeAudioWithRedCover() throws -> URL {
        let base64 = """
        ZkxhQwAAACICQAJAAAALAAANAfQA8AAAfQDPfPmXhR+6DtuwUkhBzje9BgABpAAAAAMAAAAJaW1hZ2UvcG5nAAAAAAAAAIAA
        AACAAAAAGAAAAAAAAAF7iVBORw0KGgoAAAANSUhEUgAAAIAAAACACAIAAABMXPacAAAACXBIWXMAAAABAAAAAQBPJcTWAAAB
        LUlEQVR4nO3RQQkAMAzAwBXmX/KYjHs0pyCQeSfS1QHbNQBrANYArAFYA7AGYA3AGoA1AGsA1gCsAVgDsAZgDcAagDUAawDW
        AKwBWAOwBmANwBqANQBrANYArAFYA7AGYA3AGoA1AGsA1gCsAVgDsAZgDcAagDUAawDWAKwBWAOwBmANwBqANQBrANYArAFY
        A7AGYA3AGoA1AGsA1gCsAVgDsAZgDcAagDUAawDWAKwBWAOwBmANwBqANQBrANYArAFYA7AGYA3AGoA1AGsA1gCsAVgDsAZg
        DcAagDUAawDWAKwBWAOwBmANwBqANQBrANYArAFYA7AGYA3AGoA1AGsA1gCsAVgDsAZgDcAagDUAawDWAKwBWAOwBmANwBqA
        NQBrANYArAFYA7AGYB+UcwL8g3WPkAAAAABJRU5ErkJggoQAADwNAAAATGF2ZjYyLjEyLjEwMgIAAAAKAAAAdGl0bGU9ZGVt
        bxUAAABlbmNvZGVyPUxhdmY2Mi4xMi4xMDL/+CQIAMoAAADOdv/4JAgBzQAAAKIO//gkCALEAAAAFob/+CQIA8MAAAB6/v/4
        JAgE1gAAAP+T//gkCAXRAAAAk+v/+CQIBtgAAAAnY//4JAgH3wAAAEsb//gkCAjyAAAArbz/+CQICfUAAADBxP/4JAgK/AAA
        AHVM//gkCAv7AAAAGTT/+CQIDO4AAACcWf/4JAgN6QAAAPAh//gkCA7gAAAARKn/+CQID+cAAAAo0f/4JAgQugAAAAni//gk
        CBG9AAAAZZr/+CQIErQAAADREv/4JAgTswAAAL1q//gkCBSmAAAAOAf/+CQIFaEAAABUf//4JAgWqAAAAOD3//gkCBevAAAA
        jI//+CQIGIIAAABqKP/4JAgZhQAAAAZQ//gkCBqMAAAAstj/+CQIG4sAAADeoP/4JAgcngAAAFvN//gkCB2ZAAAAN7X/+CQI
        HpAAAACDPf/4JAgflwAAAO9F//gkCCAqAAAAwVv/+CQIIS0AAACtI//4JAgiJAAAABmr//gkCCMjAAAAddP/+CQIJDYAAADw
        vv/4JAglMQAAAJzG//gkCCY4AAAAKE7/+CQIJz8AAABENv/4JAgoEgAAAKKR//gkCCkVAAAAzun/+CQIKhwAAAB6Yf/4JAgr
        GwAAABYZ//gkCCwOAAAAk3T/+CQILQkAAAD/DP/4JAguAAAAAEuE//gkCC8HAAAAJ/z/+CQIMFoAAAAGz//4JAgxXQAAAGq3
        //gkCDJUAAAA3j//+CQIM1MAAACyR//4JAg0RgAAADcq//gkCDVBAAAAW1L/+CQINkgAAADv2v/4dAg3AT/KAAAApYI=
        """
        let data = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cover-\(UUID().uuidString).flac")
        try data.write(to: url, options: .atomic)
        return url
    }

    private func makeTaggedSilentWAV() throws -> URL {
        let sampleRate: UInt32 = 8_000
        let sampleCount: UInt32 = sampleRate / 4
        let audioDataSize = sampleCount * 2
        var info = Data()
        info.appendASCII("INFO")
        info.appendRIFFInfo(tag: "INAM", value: "夜航")
        info.appendRIFFInfo(tag: "IART", value: "测试艺人")
        info.appendRIFFInfo(tag: "IPRD", value: "测试专辑")

        var data = Data()
        data.appendASCII("RIFF")
        let riffSize = UInt32(4 + 24 + 8) + audioDataSize + UInt32(8 + info.count)
        data.appendLittleEndian(riffSize)
        data.appendASCII("WAVEfmt ")
        data.appendLittleEndian(UInt32(16))
        data.appendLittleEndian(UInt16(1))
        data.appendLittleEndian(UInt16(1))
        data.appendLittleEndian(sampleRate)
        data.appendLittleEndian(sampleRate * 2)
        data.appendLittleEndian(UInt16(2))
        data.appendLittleEndian(UInt16(16))
        data.appendASCII("data")
        data.appendLittleEndian(audioDataSize)
        data.append(Data(repeating: 0, count: Int(audioDataSize)))
        data.appendASCII("LIST")
        data.appendLittleEndian(UInt32(info.count))
        data.append(info)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio-presentation-\(UUID().uuidString).wav")
        try data.write(to: url, options: .atomic)
        return url
    }

    // 64 × 64 合成 H.264，12 帧/秒，含 1 个 I 帧、24 个 P 帧与 47 个 B 帧。
    private func makeSeekVideo() throws -> URL {
        let base64 = """
        AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAuZbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAJxAAAQAAAQAAAAAAAAAAAAAAAAEAAAAA
        AAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAwAAB8Z0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAAB
        AAAAAAAAF3AAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAEAAAABAAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAA
        AAEAABdwAAAIAAABAAAAAAc+bWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAAwAAABJABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRl
        b0hhbmRsZXIAAAAG6W1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAABqlzdGJsAAAAvXN0c2QA
        AAAAAAAAAQAAAK1hdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAEAAQABIAAAASAAAAAAAAAABFUxhdmM2Mi4yOC4xMDIgbGlieDI2NAAAAAAAAAAAAAAA
        GP//AAAAM2F2Y0MBZAAK/+EAGGdkAAqs2UQmwEQAAAMABAAAAwBgPEiWWAEABGjvj8v9+PgAAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAAABbUAAAW1
        AAAAGHN0dHMAAAAAAAAAAQAAAEgAAAQAAAAAFHN0c3MAAAAAAAAAAQAAAAEAAAGYY3R0cwAAAAAAAAAxAAAAAQAACAAAAAABAAAQAAAAAAIAAAQAAAAAAQAA
        EAAAAAACAAAEAAAAAAEAABAAAAAAAgAABAAAAAABAAAQAAAAAAIAAAQAAAAAAQAAEAAAAAACAAAEAAAAAAEAABAAAAAAAgAABAAAAAABAAAQAAAAAAIAAAQA
        AAAAAQAAEAAAAAACAAAEAAAAAAEAABAAAAAAAgAABAAAAAABAAAQAAAAAAIAAAQAAAAAAQAAEAAAAAACAAAEAAAAAAEAABAAAAAAAgAABAAAAAABAAAQAAAA
        AAIAAAQAAAAAAQAAEAAAAAACAAAEAAAAAAEAABAAAAAAAgAABAAAAAABAAAQAAAAAAIAAAQAAAAAAQAAEAAAAAACAAAEAAAAAAEAABAAAAAAAgAABAAAAAAB
        AAAQAAAAAAIAAAQAAAAAAQAAEAAAAAACAAAEAAAAAAEAABAAAAAAAgAABAAAAAABAAAQAAAAAAIAAAQAAAAAAQAAEAAAAAACAAAEAAAAAAEAAAwAAAAAAQAA
        BAAAAAIgc3RzYwAAAAAAAAAsAAAAAQAAAAEAAAABAAAAAgAAAAIAAAABAAAAAwAAAAEAAAABAAAABAAAAAIAAAABAAAABQAAAAEAAAABAAAABgAAAAIAAAAB
        AAAABwAAAAEAAAABAAAACAAAAAIAAAABAAAACQAAAAEAAAABAAAACgAAAAIAAAABAAAACwAAAAEAAAABAAAADAAAAAIAAAABAAAADQAAAAEAAAABAAAADgAA
        AAIAAAABAAAADwAAAAEAAAABAAAAEAAAAAIAAAABAAAAEgAAAAEAAAABAAAAEwAAAAIAAAABAAAAFAAAAAEAAAABAAAAFQAAAAIAAAABAAAAFgAAAAEAAAAB
        AAAAFwAAAAIAAAABAAAAGAAAAAEAAAABAAAAGQAAAAIAAAABAAAAGgAAAAEAAAABAAAAGwAAAAIAAAABAAAAHAAAAAEAAAABAAAAHQAAAAIAAAABAAAAHwAA
        AAEAAAABAAAAIAAAAAIAAAABAAAAIQAAAAEAAAABAAAAIgAAAAIAAAABAAAAIwAAAAEAAAABAAAAJAAAAAIAAAABAAAAJQAAAAEAAAABAAAAJgAAAAIAAAAB
        AAAAJwAAAAEAAAABAAAAKAAAAAIAAAABAAAAKQAAAAEAAAABAAAAKgAAAAIAAAABAAAAKwAAAAEAAAABAAAALAAAAAIAAAABAAAALgAAAAEAAAABAAAALwAA
        AAIAAAABAAABNHN0c3oAAAAAAAAAAAAAAEgAAAAvAAAADgAAAAwAAAAMAAAADwAAAA4AAAAMAAAADwAAAA4AAAAMAAAADwAAAA4AAAAMAAAADwAAAA4AAAAM
        AAAADwAAAA4AAAAMAAAADwAAAA4AAAAMAAAAMAAAABEAAAAPAAAADwAAAA4AAAAMAAAADwAAAA4AAAAMAAAADwAAAA4AAAAMAAAADwAAAA4AAAAMAAAADwAA
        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
        GCAHARggBwEYIAcBGCAHARggBwEYIAc=
        """
        let data = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-seek-\(UUID().uuidString).mp4")
        try data.write(to: url, options: .atomic)
        return url
    }

    private func makeRedMP4() throws -> URL {
        let base64 = """
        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
        """
        let data = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-frame-\(UUID().uuidString).mp4")
        try data.write(to: url, options: .atomic)
        return url
    }

    // 自制 6.5 秒 H.264 黑片，帧率 24000/1001，含静音 AAC，mov_text 双行字幕位于 0.5 至 2 秒。
    private func makeTextMP4() throws -> URL {
        let base64 = """
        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
        """
        return try writeCompressedMovie(base64, fileExtension: "mp4")
    }

    // 6.5 秒黑片，含两条内嵌字幕。PGS 在下方显示红色矩形，SRT 在下方显示两行文字。
    private func makeBitmapAndTextMKV() throws -> URL {
        let base64 = """
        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
        OpWnR6emHsCphj2Xy3rPPwE=
        """
        return try writeCompressedMovie(base64, fileExtension: "mkv")
    }

    private func writeCompressedMovie(_ base64: String, fileExtension: String) throws -> URL {
        let compressed = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        let data = try (compressed as NSData).decompressed(using: .zlib) as Data
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-subtitles-\(UUID().uuidString).\(fileExtension)")
        try data.write(to: url, options: .atomic)
        return url
    }

    // 4 秒、12 帧每秒的 H.264 黑色视频，封装两条同一时段的 ASS 和 SSA 字幕。
    private func makeTwoSubtitleTracks() throws -> URL {
        let base64 = """
        GkXfo6NChoEBQveBAULygQRC84EIQoKIbWF0cm9za2FCh4EEQoWBAhhTgGcBAAAAAAAKQRFNm3TAv4S5HjOMTbuLU6uEFUmpZlOsgaFNu4tTq4QW
        VK5rU6yBzE27jFOrhBJUw2dTrIIFmU27jFOrhBxTu2tTrIIJ/+wBAAAAAAAAUwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFUmpZqa/hMaz2foq17GDD0JATYCETGF2ZldBhExhdmZEiYhAr0AA
        AAAAABZUrmtEx7+Ey4dPIK4BAAAAAAAAgteBAXPFiAAAAAAAAAABnIEAIrWcg3VuZIiBAIaPVl9NUEVHNC9JU08vQVZDg4EBI+ODhAT3kNXgkLCB
        oLqBWpqBAlWwhFW5gQFV7oEA7AEAAAAAAAACAABjoqcBQsAK/+EAGGdCwAraCjfkwEQAAAMABAAAAwBgPEiagAEABGjOD8iuAQAAAAAAAi7XgQJz
        xYgAAAAAAAAAApyBACK1nIN1bmSIgQCGilNfVEVYVC9BU1ODgRFV7oEAY6JB/FtTY3JpcHQgSW5mb10KU2NyaXB0VHlwZTogdjQuMDArClBsYXlS
        ZXNYOiA2NDAKUGxheVJlc1k6IDM2MApbVjQrIFN0eWxlc10KRm9ybWF0OiBOYW1lLCBGb250bmFtZSwgRm9udHNpemUsIFByaW1hcnlDb2xvdXIs
        IFNlY29uZGFyeUNvbG91ciwgT3V0bGluZUNvbG91ciwgQmFja0NvbG91ciwgQm9sZCwgSXRhbGljLCBVbmRlcmxpbmUsIFN0cmlrZU91dCwgU2Nh
        bGVYLCBTY2FsZVksIFNwYWNpbmcsIEFuZ2xlLCBCb3JkZXJTdHlsZSwgT3V0bGluZSwgU2hhZG93LCBBbGlnbm1lbnQsIE1hcmdpbkwsIE1hcmdp
        blIsIE1hcmdpblYsIEVuY29kaW5nClN0eWxlOiBEZWZhdWx0LEFyaWFsLDQ4LCZIMDAwMEZGRkYsJkgwMDAwRkZGRiwmSDAwMDAwMDAwLCZIMDAw
        MDAwMDAsMCwwLDAsMCwxMDAsMTAwLDAsMCwxLDIsMSwyLDEwLDEwLDIwLDEKW0V2ZW50c10KRm9ybWF0OiBMYXllciwgU3RhcnQsIEVuZCwgU3R5
        bGUsIE5hbWUsIE1hcmdpbkwsIE1hcmdpblIsIE1hcmdpblYsIEVmZmVjdCwgVGV4dAquAQAAAAAAAfbXgQNzxYgAAAAAAAAAA5yBACK1nIN1bmSI
        gQCGilNfVEVYVC9BU1ODgRFV7oEAY6JBxFtTY3JpcHQgSW5mb10KU2NyaXB0VHlwZTogdjQuMDAKUGxheVJlc1g6IDY0MApQbGF5UmVzWTogMzYw
        CltWNCBTdHlsZXNdCkZvcm1hdDogTmFtZSwgRm9udG5hbWUsIEZvbnRzaXplLCBQcmltYXJ5Q29sb3VyLCBTZWNvbmRhcnlDb2xvdXIsIFRlcnRp
        YXJ5Q29sb3VyLCBCYWNrQ29sb3VyLCBCb2xkLCBJdGFsaWMsIEJvcmRlclN0eWxlLCBPdXRsaW5lLCBTaGFkb3csIEFsaWdubWVudCwgTWFyZ2lu
        TCwgTWFyZ2luUiwgTWFyZ2luViwgQWxwaGFMZXZlbCwgRW5jb2RpbmcKU3R5bGU6IERlZmF1bHQsQXJpYWwsNDgsJkgwMEZGRkZGRiwmSDAwMDBG
        RkZGLCZIMDAwMDAwMDAsJkgwMDAwMDAwMCwwLDAsMSwyLDEsMiwxMCwxMCwyMCwwLDEKW0V2ZW50c10KRm9ybWF0OiBNYXJrZWQsIFN0YXJ0LCBF
        bmQsIFN0eWxlLCBOYW1lLCBNYXJnaW5MLCBNYXJnaW5SLCBNYXJnaW5WLCBFZmZlY3QsIFRleHQKElTDZ0DBv4SNLbB/c3POY8CLY8WIAAAAAAAA
        AAFnyJlFo4dFTkNPREVSRIeMTGF2YyBsaWJ4MjY0Z8ihRaOIRFVSQVRJT05Eh5MwMDowMDowNC4wMDAwMDAwMDAAc3OyY8CLY8WIAAAAAAAAAAJn
        yKFFo4hEVVJBVElPTkSHkzAwOjAwOjAzLjkwMDAwMDAwMABzc7JjwItjxYgAAAAAAAAAA2fIoUWjiERVUkFUSU9ORIeTMDA6MDA6MDMuOTAwMDAw
        MDAwAB9DtnVDmb+E9SFZueeBAKPAgQAAgAAAADhliIQ6JigACQLJycnJycnJycnXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX
        XqOOgQBTAAAAAAZBmiA6geyjjoEApwAAAAAGQZpAPoHso46BAPoAAAAABkGaYD6B7KOOgQFNAAAAAAZBmoA+geyjjoEBoQAAAAAGQZqgPoHso46B
        AfQAAAAABkGawD6B7KCtoaeCAfQAMCwwLERlZmF1bHQsLDAsMCwwLCznrKzkuIDovajlrZfluZWbgg1IoK2hp4MB9AAwLDAsRGVmYXVsdCwsMCww
        LDAsLOesrOS6jOi9qOWtl+W5lZuCDUijjoECRwAAAAAGQZrgPoHso46BApsAAAAABkGbAD6B7KOOgQLuAAAAAAZBmyA+geyjjoEDQQAAAAAGQZtA
        PoHso46BA5UAAAAABkGbYD6B7KOOgQPoAAAAAAZBm4A+geyjjoEEOwAAAAAGQZugPoHso46BBI8AAAAABkGbwD6B7KOOgQTiAAAAAAZBm+A+geyj
        joEFNQAAAAAGQZoAPoHso46BBYkAAAAABkGaID6B7KOOgQXcAAAAAAZBmkA+geyjjoEGLwAAAAAGQZpgPoHso46BBoMAAAAABkGagD6B7KOOgQbW
        AAAAAAZBmqA+geyjjoEHKQAAAAAGQZrAPoHso46BB30AAAAABkGa4D6B7KOOgQfQAAAAAAZBmwA+geyjjoEIIwAAAAAGQZsgPoHso46BCHcAAAAA
        BkGbQD6B7KOOgQjKAAAAAAZBm2A+geyjjoEJHQAAAAAGQZuAPoHso46BCXEAAAAABkGboD6B7KOOgQnEAAAAAAZBm8A+geyjjoEKFwAAAAAGQZvg
        PoHso46BCmsAAAAABkGaAD6B7KOOgQq+AAAAAAZBmiA+geyjjoELEQAAAAAGQZpAPoHso46BC2UAAAAABkGaYD6B7KOOgQu4AAAAAAZBmoA+geyj
        joEMCwAAAAAGQZqgPoHso46BDF8AAAAABkGawD6B7KOOgQyyAAAAAAZBmuA+geyjjoENBQAAAAAGQZsAPoHso46BDVkAAAAABkGbID6B7KOOgQ2s
        AAAAAAZBm0A+geyjjoEN/wAAAAAGQZtgPoHso46BDlMAAAAABkGbgD6B7KOOgQ6mAAAAAAZBm6A+geyjjoEO+QAAAAAGQZvAPoHso46BD00AAAAA
        BkGb4D6B7BxTu2u9v4RHJ/d1u4+zgQC3iveBAfGCBmDwgQm7pLOCAfS3jveBAvGCBmDwgauygg1It473gQPxggZg8IHasoINSA==
        """
        let data = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mkv")
        try data.write(to: url, options: .atomic)
        return url
    }

    private func makeEmbeddedSSAMKV() throws -> URL {
        let base64 = """
        GkXfo6NChoEBQveBAULygQRC84EIQoKIbWF0cm9za2FCh4EEQoWBAhhTgGcBAAAAAAAOAxFNm3TAv4QI5ew8TbuLU6uEFUmpZlOsgaFNu4tTq4QWVK5rU6yB
        8U27jFOrhBJUw2dTrIIDfE27jFOrhBxTu2tTrIINhOwBAAAAAAAAUwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFUmpZsu/hF6Q+5cq17GDD0JATYCNTGF2ZjYyLjEyLjEwMldBjUxhdmY2Mi4xMi4xMDJzpJBY33zt
        Q0EwqrAze5vqsMORRImIQOyQgAAAAAAWVK5rQoW/hLu6HsKuAQAAAAAAAHPXgQFzxYhjKJsbY2k5yJyBACK1nIN1bmSIgQCGj1ZfTVBFRzQvSVNPL0FWQ4OB
        ASPjg4QB/KBV4ImwgUC6gUCagQJV7oEA7AEAAAAAAAACAABjop8BZAAL/+EADCdkAAusVoMN4EGEUAEABCjuPLD9+PgArgEAAAAAAAH614ECc8WIq39ez7mC
        +i2cgQAitZyDdW5kiIEAhopTX1RFWFQvQVNTg4ERVe6BAGOiQchbU2NyaXB0IEluZm9dClNjcmlwdFR5cGU6IHY0LjAwClBsYXlSZXNYOiAxOTIwClBsYXlS
        ZXNZOiAxMDgwCgpbVjQgU3R5bGVzXQpGb3JtYXQ6IE5hbWUsIEZvbnRuYW1lLCBGb250c2l6ZSwgUHJpbWFyeUNvbG91ciwgU2Vjb25kYXJ5Q29sb3VyLCBU
        ZXJ0aWFyeUNvbG91ciwgQmFja0NvbG91ciwgQm9sZCwgSXRhbGljLCBCb3JkZXJTdHlsZSwgT3V0bGluZSwgU2hhZG93LCBBbGlnbm1lbnQsIE1hcmdpbkws
        IE1hcmdpblIsIE1hcmdpblYsIEFscGhhTGV2ZWwsIEVuY29kaW5nClN0eWxlOiBEZWZhdWx0LEFyaWFsLDU0LCZIMDBGRkZGRkYsJkgwMDAwRkZGRiwmSDAw
        MDAwMDAwLCZIODAwMDAwMDAsMCwwLDEsMywxLDIsNDAsNDAsNTAsMCwxCgpbRXZlbnRzXQpGb3JtYXQ6IE1hcmtlZCwgU3RhcnQsIEVuZCwgU3R5bGUsIE5h
        bWUsIE1hcmdpbkwsIE1hcmdpblIsIE1hcmdpblYsIEVmZmVjdCwgVGV4dAoSVMNnQOO/hDC15SBzc6BjwIBnyJpFo4dFTkNPREVSRIeNTGF2ZjYyLjEyLjEw
        MnNz4WPAi2PFiGMomxtjaTnIZ8isRaOHRU5DT0RFUkSHn0xhdmM2Mi4yOC4xMDIgaDI2NF92aWRlb3Rvb2xib3hnyKFFo4hEVVJBVElPTkSHkzAwOjAwOjAy
        LjAwMDAwMDAwMABzc9NjwItjxYirf17PuYL6LWfInkWjh0VOQ09ERVJEh5FMYXZjNjIuMjguMTAyIGFzc2fIoUWjiERVUkFUSU9ORIeTMDA6MDA6NTguNTAw
        MDAwMDAwAB9DtnVJGb+ErtZw4ueBAKNAjYEAAIAAAAA6BgUyR1ZK3FxMQz+U78URPNFDqAEAAAMAAQMAAAMAAQIAAMNQCwAAAwAAAwAAIvYMA4koAQ3/////
        gAAAAEcluCACP7oU/JH/v0bD0BtzHxUD5OV2AEEyXzAEHXUQmkWOKVVCg/grzFDfgbR5lVsS/23snQB0MXeggEGFXQo7c2fGMMaX86OogQAhAAAAACAh4QRN
        /7tleCQXIC9EPCVI5Gk9fR0GUT+cAAAcWW8roKOfgQBDAAAAABch4ghJ/wfo4tROaPBpbGRjlYAMT46EoKOegQBkAAAAABYh4wxXBPbkSefFdCit3C4IAAWv
        76Loo5mBAIUAAAAAESHkEH8DkeDmFMIXaAApJ5dYo5mBAKcAAAAAESHlFH8DkeDmFMIXaAApJ5dYo5mBAMgAAAAAESHmGH8DkeDmFMIXaAApJ5dYo5mBAOkA
        AAAAESHnHH8DkeDmFMIXaAApJ5dYo5mBAQsAAAAAESHoIH8DkeDmFMIXaAApJ5dYo5mBASwAAAAAESHpJH8DkeDmFMIXaAApJ5dYo5mBAU0AAAAAESHqKH8D
        keDmFMIXaAApJ5dYo5mBAW8AAAAAESHrLH8DkeDmFMIXaAApJ5dYo/KBAZCAAAAAGgYFFUdWStxcTEM/lO/FETzRQ6gDAAADAAGAAAAATCW4EAf/3gjjxv+E
        rpibd4OQa0O8PYKbL+gAh6ZzuakwJ9myzYorV69D/m8fYi/T1WuOQ5oMFbryHgAbCtzzATwlC/Cs4GBqRCJTFeCjqYEBsQAAAAAhIeEEf83040C1lJWweuTY
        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
        """
        let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters)!
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("embedded-ssa-\(UUID().uuidString).mkv")
        try data.write(to: url, options: .atomic)
        return url
    }
}

private final class PermissionMediaFixture {
    let url: URL

    init(url: URL) {
        self.url = url
    }

    func revokeReadAccess() throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: 0],
            ofItemAtPath: url.path
        )
    }

    func grantCurrentUserReadACL() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = ["+a", "user:\(NSUserName()) allow read", url.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ACLTestSetupFailure(status: process.terminationStatus)
        }
    }

    func cleanup() {
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
        try? FileManager.default.removeItem(at: url)
    }
}

private struct ACLTestSetupFailure: Error, CustomStringConvertible {
    let status: Int32

    var description: String {
        "为测试媒体添加当前用户读取 ACL 失败，chmod 退出码：\(status)"
    }
}

private extension Data {
    mutating func appendASCII(_ value: String) {
        append(value.data(using: .ascii)!)
    }

    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }

    mutating func appendRIFFInfo(tag: String, value: String) {
        appendASCII(tag)
        var encoded = value.data(using: .utf8)!
        encoded.append(0)
        appendLittleEndian(UInt32(encoded.count))
        append(encoded)
        if !encoded.count.isMultiple(of: 2) {
            append(0)
        }
    }
}
