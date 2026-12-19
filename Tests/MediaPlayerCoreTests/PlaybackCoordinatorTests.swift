import Foundation
import Testing
@testable import MediaPlayerCore

@MainActor
struct PlaybackCoordinatorTests {
    @Test("直接选择正在播放列表条目保留原顺序和身份，之后仍能前后切换")
    func selectsNowPlayingEntryWithoutReplacingList() async {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let media = [localMedia("first.mp4"), localMedia("second.mp4"), localMedia("third.mp4")]
        await coordinator.open(media)
        let originalIDs = coordinator.nowPlayingList.entries.map(\.id)

        await coordinator.playNowPlayingEntry(originalIDs[2])
        #expect(coordinator.nowPlayingList.currentIndex == 2)
        #expect(coordinator.nowPlayingList.entries.map(\.id) == originalIDs)
        await coordinator.previous()
        #expect(coordinator.nowPlayingList.currentMedia == media[1])
        #expect(await engine.commands == [.load(media[0]), .load(media[2]), .load(media[1])])

        await coordinator.playNowPlayingEntry(PlaylistEntryID())
        #expect(coordinator.nowPlayingList.currentIndex == 1)
    }

    @Test("播放切换只在存在当前条目时按当前状态播放或暂停")
    func togglesPlaybackForCurrentEntryOnly() async throws {
        let emptyEngine = FakePlaybackEngine()
        let emptyCoordinator = PlaybackCoordinator(engine: emptyEngine)

        await emptyCoordinator.togglePlayback()
        #expect(await emptyEngine.commands.isEmpty)

        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let media = localMedia("toggle.mp4")
        await coordinator.open(media)
        await engine.sendState(.playing)
        try await wait(for: .playing, coordinator: coordinator)

        await coordinator.togglePlayback()
        await engine.sendState(.paused)
        try await wait(for: .paused, coordinator: coordinator)
        await coordinator.togglePlayback()

        #expect(await engine.commands == [.load(media), .pause, .play])
    }

    @Test("一次打开多个本地媒体会按选择顺序形成正在播放列表并加载首项")
    func opensMultipleLocalMediaInSelectionOrder() async {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let media = [
            LocalMedia(url: URL(fileURLWithPath: "/tmp/first.mp4")),
            LocalMedia(url: URL(fileURLWithPath: "/tmp/second.mp3")),
            LocalMedia(url: URL(fileURLWithPath: "/tmp/third.mkv")),
        ]

        await coordinator.open(media)

        #expect(coordinator.nowPlayingList.entries.map(\.media) == media)
        #expect(coordinator.nowPlayingList.currentIndex == 0)
        #expect(coordinator.nowPlayingList.currentMedia == media[0])
        #expect(await engine.commands == [.load(media[0])])
    }

    @Test("新一次打开会整体替换旧正在播放列表并立即加载新首项")
    func replacesNowPlayingListWithNewSelection() async {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let oldMedia = [localMedia("old-first.mp4"), localMedia("old-second.mp4")]
        let newMedia = [localMedia("new-first.mp3"), localMedia("new-second.mkv")]

        await coordinator.open(oldMedia)
        await coordinator.open(newMedia)

        #expect(coordinator.nowPlayingList.entries.map(\.media) == newMedia)
        #expect(coordinator.nowPlayingList.currentIndex == 0)
        #expect(await engine.commands == [.load(oldMedia[0]), .load(newMedia[0])])
    }

    @Test("新打开后忽略旧加载代次迟到的失败与结束事件")
    func ignoresStaleEventsAfterReplacingNowPlayingList() async throws {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let oldMedia = [localMedia("old-first.mp4"), localMedia("old-second.mp4")]
        let newMedia = [localMedia("new-first.mp3"), localMedia("new-second.mkv")]
        await coordinator.open(oldMedia)
        let oldLoadID = try #require(await engine.loadIDs.first)

        await coordinator.open(newMedia)
        let newLoadID = try #require(await engine.loadIDs.last)
        engine.send(.playbackStateChanged(.failed(.unreadable), loadID: oldLoadID))
        engine.send(.playbackEnded(loadID: oldLoadID))
        engine.send(.playbackStateChanged(.playing, loadID: newLoadID))
        try await wait(for: .playing, coordinator: coordinator)

        #expect(coordinator.nowPlayingList.entries.map(\.media) == newMedia)
        #expect(coordinator.nowPlayingList.currentIndex == 0)
        #expect(await engine.commands == [.load(oldMedia[0]), .load(newMedia[0])])
    }

    @Test("文件重新授权后立即重载并忽略旧加载代次的迟到失败")
    func relocationReloadsMediaAndIgnoresStaleFailure() async throws {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let referenceID = LocalMediaReferenceID()
        let fileIdentity = LocalFileIdentity(rawValue: Data([0x41]))
        let original = LocalMedia(
            url: URL(fileURLWithPath: "/tmp/permission-recovery.wav"),
            referenceID: referenceID,
            bookmark: Data([0x42]),
            fileIdentity: fileIdentity
        )
        await coordinator.open(original)
        _ = try await coordinator.saveNowPlayingList(as: "权限恢复")
        let failedLoadID = try #require(await engine.loadIDs.last)
        engine.send(.playbackStateChanged(.failed(.unreadable), loadID: failedLoadID))
        try await waitForMissingMediaRecovery(coordinator: coordinator)
        let relocated = LocalMedia(
            url: original.url,
            referenceID: LocalMediaReferenceID(),
            bookmark: Data([0x43]),
            fileIdentity: fileIdentity
        )

        let result = try await coordinator.relocateMissingMedia(
            referenceID: referenceID,
            to: relocated
        )

        #expect(result == .relocated)
        let recoveredLoadID = try #require(await engine.loadIDs.last)
        #expect(recoveredLoadID != failedLoadID)
        engine.send(.playbackStateChanged(.failed(.corrupted), loadID: failedLoadID))
        engine.send(.playbackStateChanged(.playing, loadID: recoveredLoadID))
        try await wait(for: .playing, coordinator: coordinator)
        #expect(await engine.commands == [
            .load(original),
            .load(LocalMedia(
                url: relocated.url,
                referenceID: referenceID,
                bookmark: relocated.bookmark,
                fileIdentity: fileIdentity
            )),
        ])
    }

    @Test("协调层只发布当前加载的音频标题、艺人、专辑与封面状态")
    func publishesAudioPresentationForCurrentLoadOnly() async throws {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        await coordinator.open([localMedia("first.flac")])
        let firstLoadID = try #require(await engine.loadIDs.last)

        let expected = PlaybackMediaPresentation(
            kind: .audio,
            title: "夜航",
            artist: "测试艺人",
            album: "测试专辑",
            hasArtwork: true
        )
        engine.send(.mediaPresentationChanged(expected, loadID: firstLoadID))
        try await wait(for: expected, coordinator: coordinator)

        await coordinator.open([localMedia("second.mp4")])
        #expect(coordinator.mediaPresentation == nil)
        engine.send(.mediaPresentationChanged(
            PlaybackMediaPresentation(kind: .audio, title: "迟到标题"),
            loadID: firstLoadID
        ))
        try await Task.sleep(for: .milliseconds(10))

        #expect(coordinator.mediaPresentation == nil)
    }

    @Test("下一首与上一首按正在播放列表顺序加载相邻条目")
    func movesToNextAndPreviousMediaInOrder() async {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let media = [localMedia("first.mp4"), localMedia("second.mp3"), localMedia("third.mkv")]
        await coordinator.open(media)

        await coordinator.next()
        #expect(coordinator.nowPlayingList.currentIndex == 1)
        #expect(coordinator.nowPlayingList.currentMedia == media[1])

        await coordinator.previous()
        #expect(coordinator.nowPlayingList.currentIndex == 0)
        #expect(coordinator.nowPlayingList.currentMedia == media[0])
        #expect(await engine.commands == [.load(media[0]), .load(media[1]), .load(media[0])])
    }

    @Test("媒体自然结束后推进下一项并在列表边界停止")
    func advancesAfterNaturalEndAndStopsAtBoundary() async throws {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let media = [localMedia("first.mp4"), localMedia("second.mp3")]
        await coordinator.open(media)

        await engine.sendPlaybackEnded()
        try await wait(forCurrentIndex: 1, coordinator: coordinator)
        #expect(await engine.commands == [.load(media[0]), .load(media[1])])

        await engine.sendPlaybackEnded()
        try await wait(for: .stopped, coordinator: coordinator)
        #expect(coordinator.nowPlayingList.currentIndex == 1)
        #expect(await engine.commands == [.load(media[0]), .load(media[1])])
    }

    @Test("没有当前项或到达不重复边界时推进会请求安全停止")
    func safelyStopsWhenProgressionCannotSelectMedia() async {
        let emptyEngine = FakePlaybackEngine()
        let emptyCoordinator = PlaybackCoordinator(engine: emptyEngine)

        await emptyCoordinator.next()
        #expect(await emptyEngine.commands == [.stop])
        #expect(emptyCoordinator.nowPlayingList.currentMedia == nil)

        let boundaryEngine = FakePlaybackEngine()
        let boundaryCoordinator = PlaybackCoordinator(engine: boundaryEngine)
        let onlyMedia = localMedia("only.mp4")
        await boundaryCoordinator.open([onlyMedia])

        await boundaryCoordinator.next()
        await boundaryCoordinator.previous()
        #expect(await boundaryEngine.commands == [.load(onlyMedia), .stop, .stop])
        #expect(boundaryCoordinator.nowPlayingList.currentMedia == onlyMedia)
        #expect(boundaryCoordinator.missingMediaNotice == .none)
    }

    @Test("手动打开失败会保留当前选择并提供适用恢复操作")
    func manualOpenFailureKeepsSelectionAndOffersRecovery() async throws {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let media = [localMedia("unsupported.mp4"), localMedia("available.mp3")]
        await coordinator.open(media)

        await engine.sendState(.failed(.unsupported))
        try await wait(for: .failed(.unsupported), coordinator: coordinator)

        #expect(coordinator.nowPlayingList.currentIndex == 0)
        #expect(coordinator.nowPlayingList.currentMedia == media[0])
        #expect(coordinator.playbackFailureNotice == .recovery(PlaybackFailureRecovery(
            failure: .unsupported,
            entryID: coordinator.nowPlayingList.entries[0].id,
            mediaURL: media[0].url,
            actions: [.revealInFinder, .removeEntryFromList, .skip]
        )))
        #expect(await engine.commands == [.load(media[0])])
    }

    @Test("手动打开的首项失败不会悄悄尝试后续条目")
    func doesNotAdvanceAfterManualOpenFailure() async throws {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let media = [localMedia("first-unreadable.mp4"), localMedia("second-corrupted.mkv")]
        await coordinator.open(media)

        await engine.sendState(.failed(.unreadable))
        try await wait(for: .failed(.unreadable), coordinator: coordinator)

        #expect(coordinator.nowPlayingList.currentMedia == media[0])
        #expect(await engine.commands == [.load(media[0])])
    }

    @Test("打开本地媒体后等待真实引擎状态")
    func waitsForEngineStateAfterOpeningLocalMedia() async throws {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let media = LocalMedia(url: URL(fileURLWithPath: "/tmp/example.mp4"))

        await coordinator.open(media)

        #expect(await engine.commands == [.load(media)])
        #expect(coordinator.state == .idle)

        await engine.sendState(.playing)
        try await wait(for: .playing, coordinator: coordinator)

        #expect(coordinator.state == .playing)
    }

    @Test("解码器初始化失败只自动尝试一次软件解码并明确降级")
    func retriesDecoderInitializationOnceWithSoftwareDecoding() async throws {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let media = localMedia("hardware-decoder-failure.mp4")
        await coordinator.open(media)

        await engine.sendState(.failed(.decoderInitializationFailed))
        try await waitForCommands(count: 2, engine: engine)

        #expect(await engine.commands == [.load(media), .loadUsingSoftwareDecoding(media)])
        #expect(coordinator.playbackQualityNotice == .softwareDecodingFallback)
        #expect(coordinator.playbackFailureNotice == .none)

        let fallbackLoadID = try #require(await engine.loadIDs.last)
        engine.send(.mediaPresentationChanged(
            PlaybackMediaPresentation(
                kind: .video,
                title: "4K",
                videoDimensions: VideoDimensions(width: 3_840, height: 2_160)
            ),
            loadID: fallbackLoadID
        ))
        try await wait(
            for: .softwareDecodingFallbackFor4K,
            coordinator: coordinator
        )

        await engine.sendState(.failed(.decoderInitializationFailed))
        try await wait(for: .failed(.decoderInitializationFailed), coordinator: coordinator)
        try await Task.sleep(for: .milliseconds(10))

        #expect(await engine.commands == [.load(media), .loadUsingSoftwareDecoding(media)])
        guard case let .recovery(recovery) = coordinator.playbackFailureNotice else {
            Issue.record("软件解码失败后应发布恢复操作")
            return
        }
        #expect(recovery.failure == .decoderInitializationFailed)
        #expect(recovery.actions.contains(.retry))
    }

    @Test("软件解码的 1080p 视频继续报告完整质量门槛")
    func reportsFullQualityGateFor1080pSoftwareDecoding() async throws {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        await coordinator.open(localMedia("full-quality-1080p.mp4"))
        await engine.sendState(.failed(.decoderInitializationFailed))
        try await waitForCommands(count: 2, engine: engine)
        let loadID = try #require(await engine.loadIDs.last)

        engine.send(.mediaPresentationChanged(
            PlaybackMediaPresentation(
                kind: .video,
                title: "1080p",
                videoDimensions: VideoDimensions(width: 1_920, height: 1_080)
            ),
            loadID: loadID
        ))

        try await wait(
            for: .softwareDecodingFallbackRequiresFullQualityGate,
            coordinator: coordinator
        )
    }

    @Test("播放、暂停与停止由协调层转发并由引擎事件确认")
    func forwardsPlaybackControlsAndReflectsEngineEvents() async throws {
        let engine = FakePlaybackEngine()
        let coordinator = PlaybackCoordinator(engine: engine)
        let media = localMedia("controls.mp4")
        await coordinator.open(media)

        await coordinator.play()
        await coordinator.pause()
        await coordinator.stop()

        #expect(await engine.commands == [.load(media), .play, .pause, .stop])
        #expect(coordinator.state == .idle)

        await engine.sendState(.paused)
        try await wait(for: .paused, coordinator: coordinator)
        #expect(coordinator.state == .paused)

        await engine.sendState(.stopped)
        try await wait(for: .stopped, coordinator: coordinator)
        #expect(coordinator.state == .stopped)
    }

    @Test("恢复操作可重试、跳过或只移除应用内条目")
    func performsPlaybackFailureRecoveryActions() async throws {
        let retryEngine = FakePlaybackEngine()
        let retryCoordinator = PlaybackCoordinator(engine: retryEngine)
        let retryMedia = localMedia("retry.mp4")
        await retryCoordinator.open(retryMedia)
        await retryEngine.sendState(.failed(.corrupted))
        try await wait(for: .failed(.corrupted), coordinator: retryCoordinator)
        try await waitForRecoveryAction(.retry, coordinator: retryCoordinator)

        await retryCoordinator.retryPlaybackFailure()

        #expect(await retryEngine.commands == [.load(retryMedia), .load(retryMedia)])
        #expect(retryCoordinator.nowPlayingList.currentMedia == retryMedia)

        let skipEngine = FakePlaybackEngine()
        let skipCoordinator = PlaybackCoordinator(engine: skipEngine)
        let skipMedia = [localMedia("skip.mp4"), localMedia("next.mp3")]
        await skipCoordinator.open(skipMedia)
        await skipEngine.sendState(.failed(.unsupported))
        try await wait(for: .failed(.unsupported), coordinator: skipCoordinator)
        try await waitForRecoveryAction(.skip, coordinator: skipCoordinator)

        await skipCoordinator.skipPlaybackFailure()

        #expect(skipCoordinator.nowPlayingList.currentIndex == 1)
        #expect(await skipEngine.commands == [.load(skipMedia[0]), .load(skipMedia[1])])

        let removeEngine = FakePlaybackEngine()
        let removeCoordinator = PlaybackCoordinator(engine: removeEngine)
        let removeMedia = [localMedia("remove.mp4"), localMedia("keep.mp3")]
        await removeCoordinator.open(removeMedia)
        await removeEngine.sendState(.failed(.corrupted))
        try await wait(for: .failed(.corrupted), coordinator: removeCoordinator)
        try await waitForRecoveryAction(.removeEntryFromList, coordinator: removeCoordinator)

        try await removeCoordinator.removeFailedEntry()

        #expect(removeCoordinator.nowPlayingList.entries.map(\.media) == [removeMedia[1]])
        #expect(removeCoordinator.nowPlayingList.currentIndex == 0)
        #expect(removeCoordinator.state == .stopped)
        #expect(await removeEngine.commands == [.load(removeMedia[0]), .stop])
        await removeCoordinator.togglePlayback()
        #expect(await removeEngine.commands == [.load(removeMedia[0]), .stop, .load(removeMedia[1])])
    }

    private func wait(for expected: PlaybackState, coordinator: PlaybackCoordinator) async throws {
        if try await waitUntilTestCondition(
            for: .seconds(1),
            pollingEvery: .milliseconds(1),
            condition: { coordinator.state == expected }
        ) {
            return
        }
        throw CoordinatorStateTimeout(expected: expected, observed: coordinator.state)
    }

    private func localMedia(_ name: String) -> LocalMedia {
        LocalMedia(url: URL(fileURLWithPath: "/tmp/\(name)"))
    }

    private func wait(forCurrentIndex expected: Int, coordinator: PlaybackCoordinator) async throws {
        if try await waitUntilTestCondition(
            for: .seconds(1),
            pollingEvery: .milliseconds(1),
            condition: { coordinator.nowPlayingList.currentIndex == expected }
        ) {
            return
        }
        throw CoordinatorListTimeout(
            expected: expected,
            observed: coordinator.nowPlayingList.currentIndex
        )
    }

    private func wait(
        for expected: PlaybackMediaPresentation,
        coordinator: PlaybackCoordinator
    ) async throws {
        if try await waitUntilTestCondition(
            for: .seconds(1),
            pollingEvery: .milliseconds(1),
            condition: { coordinator.mediaPresentation == expected }
        ) {
            return
        }
        throw CoordinatorMediaPresentationTimeout(
            expected: expected,
            observed: coordinator.mediaPresentation
        )
    }

    private func waitForCommands(count: Int, engine: FakePlaybackEngine) async throws {
        if try await waitUntilTestCondition(
            for: .seconds(1),
            pollingEvery: .milliseconds(1),
            condition: { await engine.commands.count == count }
        ) {
            return
        }
        Issue.record("等待播放引擎命令超时")
    }

    private func waitForRecoveryAction(
        _ action: PlaybackFailureRecoveryAction,
        coordinator: PlaybackCoordinator
    ) async throws {
        if try await waitUntilTestCondition(
            for: .seconds(1),
            pollingEvery: .milliseconds(1),
            condition: {
                guard case let .recovery(recovery) = coordinator.playbackFailureNotice else {
                    return false
                }
                return recovery.actions.contains(action)
            }
        ) {
            return
        }
        Issue.record("等待播放失败恢复操作超时")
    }

    private func waitForMissingMediaRecovery(
        coordinator: PlaybackCoordinator
    ) async throws {
        if try await waitUntilTestCondition(
            for: .seconds(1),
            pollingEvery: .milliseconds(1),
            condition: {
                if case .recoveryRequired = coordinator.missingMediaNotice {
                    return true
                }
                return false
            }
        ) {
            return
        }
        Issue.record("等待文件缺失恢复流程超时")
    }

    private func wait(
        for expected: PlaybackQualityNotice,
        coordinator: PlaybackCoordinator
    ) async throws {
        if try await waitUntilTestCondition(
            for: .seconds(1),
            pollingEvery: .milliseconds(1),
            condition: { coordinator.playbackQualityNotice == expected }
        ) {
            return
        }
        Issue.record("等待播放质量状态超时")
    }
}

private struct CoordinatorStateTimeout: Error {
    let expected: PlaybackState
    let observed: PlaybackState
}

private struct CoordinatorListTimeout: Error {
    let expected: Int
    let observed: Int?
}

private struct CoordinatorMediaPresentationTimeout: Error {
    let expected: PlaybackMediaPresentation
    let observed: PlaybackMediaPresentation?
}

private enum PlaybackEngineCommand: Equatable, Sendable {
    case load(LocalMedia)
    case loadUsingSoftwareDecoding(LocalMedia)
    case play
    case pause
    case stop
}

private actor FakePlaybackEngine: PlaybackEngine {
    private(set) var commands: [PlaybackEngineCommand] = []
    private(set) var loadIDs: [PlaybackLoadID] = []
    nonisolated let events: AsyncStream<PlaybackEngineEvent>
    private let continuation: AsyncStream<PlaybackEngineEvent>.Continuation

    init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    func load(_ media: LocalMedia, loadID: PlaybackLoadID) {
        commands.append(.load(media))
        loadIDs.append(loadID)
    }

    func loadUsingSoftwareDecoding(_ media: LocalMedia, loadID: PlaybackLoadID) {
        commands.append(.loadUsingSoftwareDecoding(media))
        loadIDs.append(loadID)
    }

    func play() {
        commands.append(.play)
    }

    func pause() {
        commands.append(.pause)
    }

    func stop() {
        commands.append(.stop)
    }

    func seek(to position: TimeInterval) {}
    func setPlaybackRate(_ rate: Double) {}
    func setPlayerVolume(_ volume: Double) {}
    func setMuted(_ isMuted: Bool) {}

    func sendState(_ state: PlaybackState) {
        guard let loadID = loadIDs.last else { return }
        continuation.yield(.playbackStateChanged(state, loadID: loadID))
    }

    func sendPlaybackEnded() {
        guard let loadID = loadIDs.last else { return }
        continuation.yield(.playbackEnded(loadID: loadID))
    }

    nonisolated func send(_ event: PlaybackEngineEvent) {
        continuation.yield(event)
    }
}
