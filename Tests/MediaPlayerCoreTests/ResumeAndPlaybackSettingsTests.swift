import Foundation
import Testing
@testable import MediaPlayerCore

@MainActor
@Suite("续播、已播完和基础播放设置")
struct ResumeAndPlaybackSettingsTests {
    @Test("侧栏直接播放时保存上一项的新位置，各条目只恢复自己的进度")
    func directSelectionUsesPerEntryTimeline() async throws {
        let fixture = try await makePersistentFixture(entryCount: 3, resumePositions: [25, nil, 67])
        let coordinator = fixture.coordinator
        let playlist = try #require(coordinator.playlists.first)
        await fixture.engine.sendTimeline(position: 28, duration: 180)
        try await waitUntil { coordinator.position == 28 }

        try await coordinator.playEntry(playlist.entries[1].id, in: playlist.id)
        #expect(try await storedEntry(in: fixture.store, at: 0).resumePosition == 28)
        #expect(coordinator.position == 0)
        #expect(coordinator.duration == 0)
        #expect(await fixture.engine.commands.last == .seek(to: 0))

        await coordinator.playNowPlayingEntry(playlist.entries[2].id)
        #expect(coordinator.position == 67)
        #expect(await fixture.engine.commands.last == .seek(to: 67))
        try await coordinator.playEntry(playlist.entries[0].id, in: playlist.id)
        #expect(coordinator.position == 28)
        #expect(await fixture.engine.commands.last == .seek(to: 28))
    }

    enum EntryChange: CaseIterable {
        case sidebar, next, previous, openFile, naturalEnd
    }

    @Test("切换前保存中断会保留条目和错误，重试后进度或完成状态生效", arguments: EntryChange.allCases)
    func interruptedSaveKeepsCurrentEntry(change: EntryChange) async throws {
        let entries = (0..<3).map { index in
            PlaylistEntry(
                media: PersistentLocalMediaReference(
                    id: LocalMediaReferenceID(), bookmark: Data([UInt8(index)]),
                    lastKnownPath: "/tmp/item-\(index).mp4"
                ),
                resumePosition: 25
            )
        }
        let list = Playlist(name: "中途切换", entries: entries, currentEntryID: entries[1].id)
        let store = InterruptedPlaylistStore(
            interrupting: .snapshot, library: PlaylistLibrary(playlists: [list], activePlaylistID: list.id)
        )
        let engine = ProgressFakePlaybackEngine()
        let coordinator = PlaybackCoordinator(
            engine: engine, playlistStore: store, timeSource: MutablePlaybackTimeSource()
        )
        try await coordinator.restorePersistentState()
        await coordinator.play()
        await engine.sendState(.playing)
        await engine.sendTimeline(position: 28, duration: 180)
        try await waitUntil { coordinator.position == 28 }

        func selectDestination(accepted: Bool) async throws {
            switch change {
            case .sidebar: try await coordinator.playEntry(entries[2].id, in: list.id)
            case .next, .naturalEnd: await coordinator.next()
            case .previous: await coordinator.previous()
            case .openFile:
                let opened = await coordinator.open([LocalMedia(url: URL(fileURLWithPath: "/tmp/open.mp4"))])
                #expect(opened == accepted)
            }
        }
        if change == .naturalEnd {
            await engine.finish()
            try await waitUntil { coordinator.state == .stopped || coordinator.displayedEntryID != entries[1].id }
        } else {
            try await selectDestination(accepted: false)
        }
        #expect(coordinator.persistenceNotice == .failed("快照写入中断"))
        #expect(coordinator.displayedEntryID == entries[1].id)
        #expect(await store.loadLibrary().playlists == [list])
        #expect(await engine.commands.filter { $0 == .load }.count == 1)

        try await selectDestination(accepted: true)
        #expect(coordinator.persistenceNotice == .none)
        #expect(coordinator.displayedEntryID != entries[1].id)
        let saved = try #require(await store.loadLibrary().playlists.first?.entries[1])
        #expect(saved.resumePosition == (change == .naturalEnd ? nil : 28))
        #expect(saved.isCompleted == (change == .naturalEnd))
    }

    @Test("侧栏切换播放来源时应用各自的速度，切回后不会覆盖另一份列表的速度")
    func sidebarSelectionUsesDestinationPlaybackRate() async throws {
        let fixture = try await makePersistentFixture(entryCount: 1)
        let coordinator = fixture.coordinator
        let first = try #require(coordinator.playlists.first)
        await coordinator.setPlaybackRate(1.5)
        let second = try await coordinator.createPlaylist(named: "语音")
        let other = try await coordinator.add(LocalMedia(
            url: URL(fileURLWithPath: "/tmp/audio.m4a"), bookmark: Data([3])
        ), to: second.id)
        #expect(coordinator.playbackRate == 1.5)
        try await coordinator.playEntry(other.id, in: second.id)
        #expect(coordinator.playbackRate == 1)
        await coordinator.setPlaybackRate(0.75)
        try await coordinator.playEntry(first.entries[0].id, in: first.id)
        #expect(coordinator.playbackRate == 1.5)
        await coordinator.open(LocalMedia(url: URL(fileURLWithPath: "/tmp/temporary.mp4")))
        #expect(coordinator.playbackRate == 1)
        #expect(await fixture.store.loadLibrary().playlists.map(\.playbackRate) == [1.5, 0.75])
        let rates = await fixture.engine.commands.compactMap { command -> Double? in
            if case let .setRate(rate) = command { return rate }
            return nil
        }
        #expect(rates == [1, 1.5, 1, 0.75, 1.5, 1])
    }

    @Test("播放超过十秒后约每五秒保存，并在暂停前保存最后位置")
    func periodicallySavesValidResumePositionAndSavesBeforePause() async throws {
        let fixture = try await makePersistentFixture(entryCount: 1)

        await fixture.engine.sendTimeline(position: 9, duration: 120)
        try await waitUntil { fixture.coordinator.position == 9 }
        #expect(try await storedEntry(in: fixture.store, at: 0).resumePosition == nil)

        await fixture.engine.sendTimeline(position: 11, duration: 120)
        try await waitUntil {
            try await storedEntry(in: fixture.store, at: 0).resumePosition == 11
        }
        await fixture.engine.sendTimeline(position: 15, duration: 120)
        try await Task.sleep(for: .milliseconds(10))
        #expect(try await storedEntry(in: fixture.store, at: 0).resumePosition == 11)

        fixture.timeSource.advance(by: 4)
        await fixture.engine.sendTimeline(position: 17, duration: 120)
        try await Task.sleep(for: .milliseconds(10))
        #expect(try await storedEntry(in: fixture.store, at: 0).resumePosition == 11)
        fixture.timeSource.advance(by: 1)
        await fixture.engine.sendTimeline(position: 19, duration: 120)
        try await waitUntil {
            try await storedEntry(in: fixture.store, at: 0).resumePosition == 19
        }
        await fixture.coordinator.pause()

        #expect(try await storedEntry(in: fixture.store, at: 0).resumePosition == 19)
        #expect(await fixture.engine.commands.last == .pause)
    }

    @Test("接近结尾会标记已播完，并在下次恢复时从头开始")
    func completedEntryRestartsFromBeginning() async throws {
        let fixture = try await makePersistentFixture(entryCount: 1)

        await fixture.engine.sendTimeline(position: 96, duration: 100)
        try await waitUntil {
            try await storedEntry(in: fixture.store, at: 0).isCompleted
        }
        await fixture.coordinator.prepareToTerminate()

        let restartedEngine = ProgressFakePlaybackEngine()
        let restarted = PlaybackCoordinator(engine: restartedEngine, playlistStore: fixture.store)
        try await restarted.restorePersistentState()
        await restarted.play()

        #expect(try await storedEntry(in: fixture.store, at: 0).resumePosition == nil)
        #expect(await restartedEngine.commands.contains(.seek(to: 0)))
    }

    @Test("用户主动回到开头后退出会清除续播位置")
    func seekingToBeginningClearsResumePosition() async throws {
        let fixture = try await makePersistentFixture(entryCount: 1, resumePositions: [48])

        await fixture.coordinator.seek(to: 0)
        await fixture.engine.sendTimeline(position: 0, duration: 120)
        await fixture.coordinator.prepareToTerminate()

        let entry = try await storedEntry(in: fixture.store, at: 0)
        #expect(entry.resumePosition == nil)
        #expect(!entry.isCompleted)
    }

    @Test("定位失败不会清除已保存的续播状态")
    func failedSeekKeepsPersistedProgress() async throws {
        let fixture = try await makePersistentFixture(entryCount: 1, resumePositions: [48])

        await fixture.coordinator.seek(to: 0)
        await fixture.engine.sendState(.failed(.engineUnavailable))
        try await waitUntil { fixture.coordinator.state == .failed(.engineUnavailable) }

        #expect(try await storedEntry(in: fixture.store, at: 0).resumePosition == 48)
        #expect(fixture.coordinator.position == 48)
    }

    @Test("自然结束后再停止不改变重播起点，重新定位则按选择播放", arguments: [false, true], [false, true])
    func replayAtBoundaryHonorsSubsequentSeek(seekAfterEnd: Bool, stopAgain: Bool) async throws {
        let engine = ProgressFakePlaybackEngine(failsSeekAfterStop: true)
        let coordinator = PlaybackCoordinator(engine: engine)
        await coordinator.open(LocalMedia(url: URL(fileURLWithPath: "/tmp/replay.m4a")))
        await engine.sendTimeline(position: 86_399.714, duration: 86_400)
        await engine.finish()
        try await waitUntil { coordinator.state == .stopped }
        #expect(coordinator.position == 86_400)
        #expect(coordinator.nowPlayingList.entries.first?.isCompleted == true)
        if seekAfterEnd {
            await coordinator.seek(to: 42)
            #expect(coordinator.position == 42)
        }
        if stopAgain {
            await coordinator.stop()
        }
        await coordinator.play()
        let commands = await engine.commands
        #expect(commands.filter { $0 == .load }.count == 2)
        #expect(commands.last == .seek(to: seekAfterEnd ? 42 : 0))
    }

    @Test("停止后定位不会向已卸载引擎发送命令，恢复播放会重新加载媒体")
    func stoppedSeekWaitsForReloadInsteadOfFailingAsCorrupted() async throws {
        let engine = ProgressFakePlaybackEngine(failsSeekAfterStop: true)
        let coordinator = PlaybackCoordinator(engine: engine)
        let media = LocalMedia(url: URL(fileURLWithPath: "/tmp/stopped-seek.mp4"))
        await coordinator.open(media)
        await engine.sendTimeline(position: 39, duration: 60)
        try await waitUntil { coordinator.position == 39 }

        await coordinator.stop()
        await engine.sendState(.stopped)
        try await waitUntil { coordinator.state == .stopped }
        await coordinator.skipForward()
        try await Task.sleep(for: .milliseconds(10))

        #expect(coordinator.state == .stopped)
        #expect(coordinator.position == 49)
        #expect(await engine.commands.last == .stop)

        await coordinator.play()

        let commands = await engine.commands
        #expect(commands.filter { $0 == .load }.count == 2)
        #expect(commands.last == .seek(to: 49))
        #expect(!commands.suffix(2).contains(.play))
    }

    @Test("片尾继续快进或拖到最右端，重播仍从头开始", arguments: [false, true])
    func seekingToEndKeepsReplayAtBeginning(skipForward: Bool) async throws {
        let fixture = try await makeCompletedFixture()
        let coordinator = fixture.coordinator
        if skipForward {
            await coordinator.skipForward()
        } else {
            await coordinator.seek(to: 42)
            await coordinator.seek(to: 180)
        }
        #expect(coordinator.position == 180)
        #expect(try await storedEntry(in: fixture.store, at: 0).isCompleted)
        await coordinator.play()
        #expect(await fixture.engine.commands.last == .seek(to: 0))
    }

    @Test("片尾重新定位仅在超过十秒且未到完成区间时续播", arguments: [
        (0.0, nil, false), (10.0, nil, false), (10.001, 10.001, false),
        (42.0, 42.0, false), (178.0, nil, true)
    ] as [(TimeInterval, TimeInterval?, Bool)])
    func savesSeekAfterNaturalEnd(target: TimeInterval, resume: TimeInterval?, completed: Bool) async throws {
        let fixture = try await makeCompletedFixture()
        let coordinator = fixture.coordinator
        let before = await fixture.engine.commands
        await coordinator.seek(to: target)
        #expect(await fixture.engine.commands == before)
        let stored = try await storedEntry(in: fixture.store, at: 0)
        #expect(stored.isCompleted == completed)
        #expect(stored.resumePosition == resume)
        #expect(await coordinator.prepareToTerminate())

        let engine = ProgressFakePlaybackEngine()
        let restored = PlaybackCoordinator(engine: engine, playlistStore: fixture.store)
        try await restored.restorePersistentState()
        #expect(restored.state == .paused)
        #expect(restored.position == (resume ?? 0))
        await restored.play()
        #expect(await engine.commands.last == .seek(to: resume ?? 0))
    }

    @Test("重启后读取时长前快进不会越过有效续播位置，仍可回退")
    func restoredEntryCannotSeekBeyondUnknownDuration() async throws {
        let fixture = try await makePersistentFixture(entryCount: 1, resumePositions: [170])
        let engine = ProgressFakePlaybackEngine()
        let restored = PlaybackCoordinator(engine: engine, playlistStore: fixture.store)
        try await restored.restorePersistentState()
        #expect(restored.duration == 0)
        #expect(!restored.canSkipForward)
        await restored.skipForward()
        await restored.skipForward()
        #expect(restored.position == 170)
        #expect(try await storedEntry(in: fixture.store, at: 0).resumePosition == 170)
        await restored.skipBackward()
        #expect(try await storedEntry(in: fixture.store, at: 0).resumePosition == 160)
        #expect(restored.canSkipForward)
        await restored.skipForward()
        #expect(restored.position == 170)
        #expect(!restored.canSkipForward)
        await restored.seek(to: 166)
        await restored.skipForward()
        #expect(restored.position == 170)
        await restored.skipBackward()
        #expect(await engine.commands.isEmpty)
        await restored.play()
        #expect(await engine.commands.last == .seek(to: 160))
        await engine.sendTimeline(position: 160, duration: 180)
        try await waitUntil { restored.duration == 180 }
        #expect(restored.canSkipForward)
        await restored.skipForward()
        #expect(await engine.commands.last == .seek(to: 170))
    }

    @Test("恢复旧条目时忽略未超过十秒的历史进度", arguments: [9.9, 10.0, 10.001])
    func ignoresLegacyResumeAtOrBelowMinimum(seconds: TimeInterval) async throws {
        let fixture = try await makePersistentFixture(entryCount: 1, resumePositions: [seconds])
        let expected = seconds > 10 ? seconds : 0
        #expect(fixture.coordinator.position == expected)
        #expect(await fixture.engine.commands.last == .seek(to: expected))
    }

    @Test("播放中途失败会保存最后有效续播位置")
    func playbackFailurePersistsLastConfirmedPosition() async throws {
        let fixture = try await makePersistentFixture(entryCount: 1)

        await fixture.engine.sendTimeline(position: 11, duration: 120)
        try await waitUntil {
            try await storedEntry(in: fixture.store, at: 0).resumePosition == 11
        }
        await fixture.engine.sendTimeline(position: 27, duration: 120)
        try await waitUntil { fixture.coordinator.position == 27 }
        #expect(try await storedEntry(in: fixture.store, at: 0).resumePosition == 11)

        await fixture.engine.sendState(.failed(.corrupted))
        try await waitUntil {
            try await storedEntry(in: fixture.store, at: 0).resumePosition == 27
        }

        #expect(fixture.coordinator.state == .failed(.corrupted))
        #expect(fixture.coordinator.position == 27)
    }

    @Test("连续拖动只把最新定位目标确认为最终保存位置")
    func consecutiveSeeksPersistLatestConfirmedTarget() async throws {
        let fixture = try await makePersistentFixture(entryCount: 1, resumePositions: [48])

        await fixture.coordinator.seek(to: 0)
        await fixture.coordinator.seek(to: 30)
        await fixture.engine.sendTimeline(position: 0, duration: 120)
        try await Task.sleep(for: .milliseconds(10))
        #expect(fixture.coordinator.position == 30)
        #expect(try await storedEntry(in: fixture.store, at: 0).resumePosition == 48)

        await fixture.engine.sendTimeline(position: 30, duration: 120)
        try await waitUntil {
            try await storedEntry(in: fixture.store, at: 0).resumePosition == 30
        }
    }

    @Test("退出前保存失败会拒绝终止并保留可见错误")
    func failedTerminationSaveCancelsTermination() async throws {
        let entry = PlaylistEntry(
            media: PersistentLocalMediaReference(
                id: LocalMediaReferenceID(),
                bookmark: Data([0x01]),
                lastKnownPath: "/tmp/termination.mp4"
            ),
            resumePosition: 21
        )
        let playlist = Playlist(name: "退出保存", entries: [entry], currentEntryID: entry.id)
        let store = InterruptedPlaylistStore(
            interrupting: .snapshot, library: PlaylistLibrary(playlists: [playlist], activePlaylistID: playlist.id)
        )
        let coordinator = PlaybackCoordinator(
            engine: ProgressFakePlaybackEngine(),
            playlistStore: store
        )
        try await coordinator.restorePersistentState()

        #expect(!(await coordinator.prepareToTerminate()))
        #expect(coordinator.persistenceNotice == .failed("快照写入中断"))
        #expect(await coordinator.prepareToTerminate())
        #expect(coordinator.persistenceNotice == .none)
    }

    @Test("同一本地媒体的不同条目保存互不影响")
    func duplicateMediaEntriesKeepIndependentProgress() async throws {
        let sharedReferenceID = LocalMediaReferenceID()
        let fixture = try await makePersistentFixture(
            entryCount: 2,
            sharedReferenceID: sharedReferenceID
        )

        await fixture.engine.sendTimeline(position: 21, duration: 200)
        try await waitUntil {
            try await storedEntry(in: fixture.store, at: 0).resumePosition == 21
        }
        await fixture.coordinator.next()
        #expect(await fixture.store.loadLibrary().playlists[0].currentEntryID
            == fixture.coordinator.nowPlayingList.entries[1].id)
        await fixture.engine.sendTimeline(position: 44, duration: 200)
        try await waitUntil {
            try await storedEntry(in: fixture.store, at: 1).resumePosition == 44
        }

        let library = await fixture.store.loadLibrary()
        #expect(library.playlists[0].entries.map(\.media.id) == [sharedReferenceID, sharedReferenceID])
        #expect(library.playlists[0].entries.map(\.resumePosition) == [21, 44])
    }

    @Test("定位步长、Playlist 速度和应用级音量静音会发往引擎并持久化")
    func controlsSeekRateAndApplicationAudioSettings() async throws {
        let fixture = try await makePersistentFixture(entryCount: 1)
        await fixture.engine.sendTimeline(position: 40, duration: 100)
        try await waitUntil { fixture.coordinator.position == 40 }

        await fixture.coordinator.setSeekStep(30)
        await fixture.coordinator.skipForward()
        await fixture.coordinator.skipBackward()
        await fixture.coordinator.setPlaybackRate(1.5)
        await fixture.coordinator.setPlayerVolume(0.35)
        await fixture.coordinator.setMuted(true)
        let activePlaylistID = try #require(fixture.coordinator.activePlaylistID)
        try await fixture.coordinator.renamePlaylist(id: activePlaylistID, to: "保留播放设置")

        #expect(await fixture.engine.commands.suffix(5) == [
            .seek(to: 70), .seek(to: 40), .setRate(1.5), .setVolume(0.35), .setMuted(true),
        ])
        let library = await fixture.store.loadLibrary()
        #expect(library.playlists[0].playbackRate == 1.5)
        #expect(library.playlists[0].name == "保留播放设置")
        #expect(library.playerVolume == 0.35)
        #expect(library.isMuted)
        #expect(library.seekStep == 30)

        let restoredEngine = ProgressFakePlaybackEngine()
        let restored = PlaybackCoordinator(engine: restoredEngine, playlistStore: fixture.store)
        try await restored.restorePersistentState()
        #expect(restored.playbackRate == 1.5)
        #expect(restored.playerVolume == 0.35)
        #expect(restored.isMuted)
        #expect(restored.seekStep == 30)
        #expect(restored.state == .paused)
        await restored.play()
        #expect(await restoredEngine.commands == [
            .load, .setRate(1.5), .setVolume(0.35), .setMuted(true), .seek(to: 40),
        ])
    }

    @Test("基础设置持久化失败时回滚用户可见状态和引擎设置")
    func rollsBackSettingsWhenPersistenceFails() async {
        let engine = ProgressFakePlaybackEngine()
        let coordinator = PlaybackCoordinator(
            engine: engine,
            playlistStore: UnavailablePlaylistStore(message: "磁盘不可用")
        )

        await coordinator.setPlayerVolume(0.25)
        await coordinator.setMuted(true)
        await coordinator.setSeekStep(30)

        #expect(coordinator.playerVolume == 1)
        #expect(!coordinator.isMuted)
        #expect(coordinator.seekStep == 10)
        #expect(coordinator.persistenceNotice == .failed("磁盘不可用"))
        #expect(await engine.commands == [
            .setVolume(0.25), .setVolume(1), .setMuted(true), .setMuted(false),
        ])
    }

    private func makeCompletedFixture() async throws -> PersistentFixture {
        let fixture = try await makePersistentFixture(entryCount: 1)
        await fixture.engine.sendTimeline(position: 179.8, duration: 180)
        await fixture.engine.finish()
        try await waitUntil { fixture.coordinator.state == .stopped }
        return fixture
    }

    private func makePersistentFixture(
        entryCount: Int,
        resumePositions: [TimeInterval?] = [],
        sharedReferenceID: LocalMediaReferenceID? = nil
    ) async throws -> PersistentFixture {
        let entries = (0..<entryCount).map { index in
            PlaylistEntry(
                media: PersistentLocalMediaReference(
                    id: sharedReferenceID ?? LocalMediaReferenceID(),
                    bookmark: Data([UInt8(index)]),
                    lastKnownPath: "/tmp/item-\(index).mp4"
                ),
                resumePosition: resumePositions.indices.contains(index) ? resumePositions[index] : nil
            )
        }
        let playlist = Playlist(
            name: "测试 Playlist",
            entries: entries,
            currentEntryID: entries.first?.id
        )
        let store = InMemoryPlaylistStore()
        try await store.create(playlist)
        let engine = ProgressFakePlaybackEngine()
        let timeSource = MutablePlaybackTimeSource()
        let coordinator = PlaybackCoordinator(
            engine: engine,
            playlistStore: store,
            timeSource: timeSource
        )
        try await coordinator.restorePersistentState()
        await coordinator.play()
        return PersistentFixture(
            coordinator: coordinator,
            engine: engine,
            store: store,
            timeSource: timeSource
        )
    }

    private func storedEntry(
        in store: InMemoryPlaylistStore,
        at index: Int
    ) async throws -> PlaylistEntry {
        let library = await store.loadLibrary()
        return try #require(library.playlists.first?.entries[index])
    }

    private func waitUntil(
        _ condition: @escaping @MainActor @Sendable () async throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("等待协调层公开状态或持久化结果超时")
    }
}

private struct PersistentFixture {
    let coordinator: PlaybackCoordinator
    let engine: ProgressFakePlaybackEngine
    let store: InMemoryPlaylistStore
    let timeSource: MutablePlaybackTimeSource
}

private final class MutablePlaybackTimeSource: PlaybackTimeSource, @unchecked Sendable {
    private(set) var now: TimeInterval = 0

    func advance(by interval: TimeInterval) {
        now += interval
    }
}

private enum ProgressEngineCommand: Equatable, Sendable {
    case load
    case play
    case pause
    case stop
    case seek(to: TimeInterval)
    case setRate(Double)
    case setVolume(Double)
    case setMuted(Bool)
}

private actor ProgressFakePlaybackEngine: PlaybackEngine {
    private(set) var commands: [ProgressEngineCommand] = []
    nonisolated let events: AsyncStream<PlaybackEngineEvent>
    private let continuation: AsyncStream<PlaybackEngineEvent>.Continuation
    private var loadID: PlaybackLoadID?
    private let failsSeekAfterStop: Bool
    private var isStopped = false

    init(failsSeekAfterStop: Bool = false) {
        self.failsSeekAfterStop = failsSeekAfterStop
        (events, continuation) = AsyncStream.makeStream()
    }

    func load(_ media: LocalMedia, loadID: PlaybackLoadID) {
        self.loadID = loadID
        isStopped = false
        commands.append(.load)
    }

    func play() { commands.append(.play) }
    func pause() { commands.append(.pause) }
    func stop() {
        isStopped = true
        commands.append(.stop)
    }
    func seek(to position: TimeInterval) {
        commands.append(.seek(to: position))
        if failsSeekAfterStop, isStopped, let loadID {
            continuation.yield(.playbackStateChanged(.failed(.corrupted), loadID: loadID))
        }
    }
    func setPlaybackRate(_ rate: Double) { commands.append(.setRate(rate)) }
    func setPlayerVolume(_ volume: Double) { commands.append(.setVolume(volume)) }
    func setMuted(_ isMuted: Bool) { commands.append(.setMuted(isMuted)) }

    func sendTimeline(position: TimeInterval, duration: TimeInterval) {
        guard let loadID else { return }
        continuation.yield(.timelineChanged(position: position, duration: duration, loadID: loadID))
    }

    func finish() {
        guard let loadID else { return }
        isStopped = true
        continuation.yield(.playbackEnded(loadID: loadID))
    }

    func sendState(_ state: PlaybackState) {
        guard let loadID else { return }
        continuation.yield(.playbackStateChanged(state, loadID: loadID))
    }
}
