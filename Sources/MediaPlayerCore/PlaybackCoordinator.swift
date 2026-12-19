import Combine
import Foundation

private struct LocalMediaReferenceIndex {
    private var byFileIdentity: [LocalFileIdentity: PersistentLocalMediaReference] = [:]
    private var byStandardizedPath: [String: PersistentLocalMediaReference] = [:]

    init(references: some Sequence<PersistentLocalMediaReference>) {
        for reference in references {
            insert(reference)
        }
    }

    func reference(matching media: LocalMedia) -> PersistentLocalMediaReference? {
        if let fileIdentity = media.fileIdentity {
            if let reference = byFileIdentity[fileIdentity] {
                return reference
            }
            guard let pathReference = byStandardizedPath[standardizedPath(media.url)],
                  pathReference.fileIdentity == nil else {
                return nil
            }
            return pathReference
        }
        return byStandardizedPath[standardizedPath(media.url)]
    }

    mutating func insert(_ reference: PersistentLocalMediaReference) {
        if let fileIdentity = reference.fileIdentity {
            byFileIdentity[fileIdentity] = reference
        }
        byStandardizedPath[standardizedPath(reference.lastKnownPath)] = reference
    }
}

private func standardizedPath(_ url: URL) -> String {
    url.standardizedFileURL.path
}

private func standardizedPath(_ path: String) -> String {
    standardizedPath(URL(fileURLWithPath: path))
}

public protocol PlaybackTimeSource: Sendable {
    var now: TimeInterval { get }
}

public struct SystemPlaybackTimeSource: PlaybackTimeSource {
    public init() {}

    public var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
}

public protocol PlaylistRandomizer: Sendable {
    func shuffled(_ entryIDs: [PlaylistEntryID]) -> [PlaylistEntryID]
}

public struct SystemPlaylistRandomizer: PlaylistRandomizer {
    public init() {}

    public func shuffled(_ entryIDs: [PlaylistEntryID]) -> [PlaylistEntryID] {
        entryIDs.shuffled()
    }
}

public struct NowPlayingList: Equatable, Sendable {
    public let entries: [NowPlayingEntry]
    public let currentIndex: Int?

    public var currentMedia: LocalMedia? {
        guard let currentIndex, entries.indices.contains(currentIndex) else { return nil }
        return entries[currentIndex].media
    }

    public var hasPlayableCurrentEntry: Bool {
        guard let currentIndex, entries.indices.contains(currentIndex) else { return false }
        return !entries[currentIndex].isMediaMissing
    }

    public init(entries: [NowPlayingEntry] = [], currentIndex: Int? = nil) {
        self.entries = entries
        self.currentIndex = currentIndex
    }

    public init(entries: [LocalMedia], currentIndex: Int? = nil) {
        self.init(entries: entries.map { NowPlayingEntry(media: $0) }, currentIndex: currentIndex)
    }

    func moving(by offset: Int) -> NowPlayingList? {
        guard let currentIndex else { return nil }
        let destination = currentIndex + offset
        guard entries.indices.contains(destination) else { return nil }
        return NowPlayingList(entries: entries, currentIndex: destination)
    }
}

public enum SubtitleAutoPolicy: Equatable, Codable, Sendable {
    case automatic
    case always
    case never
}

public struct DefaultTrackRules: Equatable, Codable, Sendable {
    public let preferredAudioLanguages: [String]
    public let preferredSubtitleLanguages: [String]
    public let subtitleAutoPolicy: SubtitleAutoPolicy

    public init(
        preferredAudioLanguages: [String] = [],
        preferredSubtitleLanguages: [String] = [],
        subtitleAutoPolicy: SubtitleAutoPolicy = .automatic
    ) {
        self.preferredAudioLanguages = preferredAudioLanguages
        self.preferredSubtitleLanguages = preferredSubtitleLanguages
        self.subtitleAutoPolicy = subtitleAutoPolicy
    }
}

public enum ActiveSubtitleSelection: Equatable, Sendable {
    case off
    case embedded(EmbeddedSubtitleTrackID)
    case external(ExternalSubtitleReferenceID)
}

public struct TrackSelectionState: Equatable, Sendable {
    public let audioTrackID: AudioTrackID?
    public let subtitle: ActiveSubtitleSelection

    public init(audioTrackID: AudioTrackID? = nil, subtitle: ActiveSubtitleSelection = .off) {
        self.audioTrackID = audioTrackID
        self.subtitle = subtitle
    }
}

public enum TrackNotice: Equatable, Sendable {
    case none
    case preferenceUnavailable(String)
    case selectionFailed(String)
    case externalSubtitleMissing(String)
    case externalSubtitleDamaged(String)
}

public enum MissingMediaNotice: Equatable, Sendable {
    case none
    case recoveryRequired(entryID: PlaylistEntryID, referenceID: LocalMediaReferenceID)
    case noPlayableEntries(missingCount: Int)
    case replacementConfirmationRequired(MediaReplacementImpact)
}

/// 一次移除的撤销信息。只恢复对应条目，保留其余条目的实时进度和列表设置。
public struct SidebarRemoval: Sendable, Identifiable {
    public let id: PlaylistEntryID
    public let name: String
    public let playlistID: PlaylistID?
    public let remainingIDs: [PlaylistEntryID]
    fileprivate let index: Int
    fileprivate let saved: PlaylistEntry?
    fileprivate let queued: NowPlayingEntry?
    fileprivate let wasCurrent: Bool
    fileprivate let randomRound: RandomPlaybackRound?
    fileprivate let roundVersion: UInt64
    fileprivate let replacementVersion: UInt64
    fileprivate let successors: [PlaylistEntryID]
}

@MainActor
public final class PlaybackCoordinator: ObservableObject {
    @Published public private(set) var state: PlaybackState = .idle
    @Published public private(set) var nowPlayingList = NowPlayingList()
    @Published public private(set) var playlists: [Playlist] = []
    @Published public private(set) var activePlaylistID: PlaylistID?
    @Published public private(set) var browsingPlaylistID: PlaylistID?
    @Published public private(set) var detachedNowPlayingEntry: NowPlayingEntry?
    public var displayedEntryID: PlaylistEntryID? {
        (currentEntry ?? detachedNowPlayingEntry)?.id
    }
    public var displayedMedia: LocalMedia? {
        (currentEntry ?? detachedNowPlayingEntry)?.media
    }
    public var canSkipForward: Bool {
        displayedMedia != nil && (duration > 0 || position < seekUpperBound)
    }
    @Published public private(set) var persistenceNotice: PlaylistPersistenceNotice = .none
    @Published public private(set) var position: TimeInterval = 0
    @Published public private(set) var duration: TimeInterval = 0
    @Published public private(set) var playbackRate: Double = 1
    @Published public private(set) var playerVolume: Double = 1
    @Published public private(set) var isMuted = false
    @Published public private(set) var seekStep: TimeInterval
    @Published public private(set) var availableAudioTracks: [AudioTrackOption] = []
    @Published public private(set) var availableEmbeddedSubtitleTracks: [EmbeddedSubtitleTrackOption] = []
    @Published public private(set) var trackSelection = TrackSelectionState()
    @Published public private(set) var trackNotice: TrackNotice = .none
    @Published public private(set) var missingMediaNotice: MissingMediaNotice = .none
    @Published public private(set) var mediaPresentation: PlaybackMediaPresentation?
    @Published public private(set) var playbackFailureNotice: PlaybackFailureNotice = .none
    @Published public private(set) var playbackQualityNotice: PlaybackQualityNotice = .none

    public var missingMediaCount: Int {
        nowPlayingList.entries.count(where: \.isMediaMissing)
    }

    public func playbackState(for entryID: PlaylistEntryID, in playlistID: PlaylistID?) -> PlaybackState? {
        guard activePlaylistID == playlistID, currentEntry?.id == entryID else { return nil }
        return state
    }

    private enum PendingLoadPosition {
        case current
        case beginning
    }

    private let engine: any PlaybackEngine
    private let playlistStore: any PlaylistStore
    private let persistentMediaAccess: any PersistentMediaAccess
    private let timeSource: any PlaybackTimeSource
    private let externalSubtitleAccess: any PersistentExternalSubtitleAccess
    private let defaultTrackRules: DefaultTrackRules
    private let randomizer: any PlaylistRandomizer
    private let mediaReplacementAssessor: any MediaReplacementAssessing
    private let messages: any MediaPlayerMessageLocalizing
    private var eventTask: Task<Void, Never>?
    private var pendingLoadPosition: PendingLoadPosition?
    private var activeLoadID: PlaybackLoadID?
    private var nextLoadID: UInt64 = 0
    private var latestOpenRequest: UUID?
    private var lastPersistedPosition: TimeInterval?
    private var lastProgressSaveTime: TimeInterval
    private var lastConfirmedPosition: TimeInterval = 0
    private var pendingSeekTarget: TimeInterval?
    private var detachedSuccessorEntryIDs: [PlaylistEntryID] = []
    // 相邻两轮可能恰好同序。只在本次会话内区分撤销操作所属的轮次。
    private var roundVersions: [PlaylistID: UInt64] = [:]
    private var replacementVersions: [LocalMediaReferenceID: UInt64] = [:]
    private var automaticLoadIDs: Set<PlaybackLoadID> = []
    private var softwareDecodingLoadIDs: Set<PlaybackLoadID> = []
    private var automaticFailures: [PlaybackFailureRecovery] = []

    public init(
        engine: any PlaybackEngine,
        playlistStore: any PlaylistStore = InMemoryPlaylistStore(),
        persistentMediaAccess: any PersistentMediaAccess = LastKnownPathMediaAccess(),
        seekStep: TimeInterval = 10,
        timeSource: any PlaybackTimeSource = SystemPlaybackTimeSource(),
        externalSubtitleAccess: any PersistentExternalSubtitleAccess = LastKnownPathExternalSubtitleAccess(),
        defaultTrackRules: DefaultTrackRules = DefaultTrackRules(),
        randomizer: any PlaylistRandomizer = SystemPlaylistRandomizer(),
        mediaReplacementAssessor: any MediaReplacementAssessing = DefaultMediaReplacementAssessor(),
        messages: any MediaPlayerMessageLocalizing = SimplifiedChineseMediaPlayerMessages()
    ) {
        self.engine = engine
        self.playlistStore = playlistStore
        self.persistentMediaAccess = persistentMediaAccess
        self.seekStep = max(1, seekStep)
        self.timeSource = timeSource
        lastProgressSaveTime = timeSource.now
        self.externalSubtitleAccess = externalSubtitleAccess
        self.defaultTrackRules = defaultTrackRules
        self.randomizer = randomizer
        self.mediaReplacementAssessor = mediaReplacementAssessor
        self.messages = messages
        eventTask = Task { [weak self, events = engine.events] in
            for await event in events {
                guard let self else { return }
                await receive(event)
            }
        }
    }

    @discardableResult
    public func open(_ media: LocalMedia) async -> Bool {
        await open([media])
    }

    @discardableResult
    public func open(_ mediaItems: [LocalMedia]) async -> Bool {
        await open(mediaItems.map { NowPlayingEntry(media: $0) })
    }

    /// 返回本次打开的列表是否已接管播放，供调用方决定保留哪一组文件访问权限。
    @discardableResult
    public func open(_ entries: [NowPlayingEntry]) async -> Bool {
        guard let first = entries.first, await saveBeforeChangingEntry() else { return false }
        // 加载中允许移除或重排首项。只有下一次成功接管的打开请求才能替代这批文件。
        let request = UUID()
        latestOpenRequest = request
        resetAutomaticFailureCycle()
        nowPlayingList = NowPlayingList(entries: entries, currentIndex: 0)
        if activePlaylistID != nil { playbackRate = 1 }
        activePlaylistID = nil
        detachedNowPlayingEntry = nil
        detachedSuccessorEntryIDs = []
        persistenceNotice = .none
        missingMediaNotice = .none
        pendingLoadPosition = nil
        playbackFailureNotice = .none
        resetTimeline(for: first)
        await load(first.media)
        return latestOpenRequest == request
    }

    @discardableResult
    public func createPlaylist(named requestedName: String) async throws -> Playlist {
        let name = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            persistenceNotice = .failed(messages.playlistNameEmpty())
            throw PlaylistPersistenceError.emptyName
        }
        let playlist = Playlist(name: name, entries: [])
        try await commit(playlists + [playlist], activePlaylistID: activePlaylistID)
        browsingPlaylistID = playlist.id
        persistenceNotice = .saved(name)
        return playlist
    }

    public func renamePlaylist(id: PlaylistID, to requestedName: String) async throws {
        let name = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            persistenceNotice = .failed(messages.playlistNameEmpty())
            throw PlaylistPersistenceError.emptyName
        }
        guard let index = playlists.firstIndex(where: { $0.id == id }) else {
            throw PlaylistPersistenceError.playlistNotFound(id)
        }
        let existing = playlists[index]
        let renamed = existing.renamed(to: name)
        var updatedPlaylists = playlists
        updatedPlaylists[index] = renamed
        try await commit(updatedPlaylists, activePlaylistID: activePlaylistID)
        browsingPlaylistID = id
        persistenceNotice = .saved(name)
    }

    public func browsePlaylist(_ id: PlaylistID) {
        guard playlists.contains(where: { $0.id == id }) else { return }
        browsingPlaylistID = id
    }

    public func setRepeatMode(
        _ repeatMode: PlaylistRepeatMode,
        for playlistID: PlaylistID
    ) async throws {
        guard let playlistIndex = playlists.firstIndex(where: { $0.id == playlistID }) else {
            throw PlaylistPersistenceError.playlistNotFound(playlistID)
        }
        let playlist = playlists[playlistIndex]
        var updatedPlaylists = playlists
        updatedPlaylists[playlistIndex] = playlist.replacingPlaybackPolicy(
            order: playlist.playbackOrder,
            repeatMode: repeatMode,
            randomRound: playlist.randomRound
        )
        try await commit(updatedPlaylists, activePlaylistID: activePlaylistID)
    }

    public func setPlaybackOrder(
        _ order: PlaybackOrder,
        for playlistID: PlaylistID
    ) async throws {
        guard let playlistIndex = playlists.firstIndex(where: { $0.id == playlistID }) else {
            throw PlaylistPersistenceError.playlistNotFound(playlistID)
        }
        let playlist = playlists[playlistIndex]
        guard playlist.playbackOrder != order else { return }
        let round = order == .random ? makeRandomRound(for: playlist) : nil
        var updatedPlaylists = playlists
        updatedPlaylists[playlistIndex] = playlist.replacingPlaybackPolicy(
            order: order,
            repeatMode: playlist.repeatMode,
            randomRound: round
        )
        try await commit(updatedPlaylists, activePlaylistID: activePlaylistID)
        roundVersions[playlistID, default: 0] &+= 1
    }

    @discardableResult
    public func add(_ media: LocalMedia, to playlistID: PlaylistID) async throws -> PlaylistEntry {
        try await appendMedia([media], to: playlistID)[0]
    }

    @discardableResult
    public func importFolder(
        _ folder: URL,
        into playlistID: PlaylistID,
        duplicatePolicy: FolderImportDuplicatePolicy = .skipExisting,
        traverser: any FolderTraversing = FileSystemFolderTraverser(),
        mediaProbe: any FolderMediaProbing = FileSystemFolderMediaProbe()
    ) async throws -> FolderImportReport {
        guard let playlistIndex = playlists.firstIndex(where: { $0.id == playlistID }) else {
            throw PlaylistPersistenceError.playlistNotFound(playlistID)
        }
        let files = try await traverser.files(in: folder).sorted(by: folderImportNaturalLessThan)
        var mediaItems: [LocalMedia] = []
        var refreshedMediaItems: [LocalMedia] = []
        var skippedCount = 0
        var failedCount = 0
        var targetMediaIndex = LocalMediaReferenceIndex(
            references: playlists[playlistIndex].entries.map(\.media)
        )

        for file in files {
            try Task.checkCancellation()
            switch try await mediaProbe.probe(file) {
            case let .supported(media):
                guard let bookmark = media.bookmark else {
                    failedCount += 1
                    continue
                }
                if duplicatePolicy == .skipExisting,
                   targetMediaIndex.reference(matching: media) != nil {
                    skippedCount += 1
                    refreshedMediaItems.append(media)
                    continue
                }
                mediaItems.append(media)
                targetMediaIndex.insert(PersistentLocalMediaReference(
                    id: media.referenceID,
                    bookmark: bookmark,
                    lastKnownPath: media.url.path,
                    fileIdentity: media.fileIdentity
                ))
            case .unsupported:
                skippedCount += 1
            case .failed:
                failedCount += 1
            }
        }

        try Task.checkCancellation()
        let entries = try await appendMedia(
            mediaItems,
            refreshing: refreshedMediaItems,
            to: playlistID
        )
        return FolderImportReport(
            addedCount: entries.count,
            skippedCount: skippedCount,
            failedCount: failedCount
        )
    }

    @discardableResult
    public func duplicateEntry(
        _ entryID: PlaylistEntryID,
        in playlistID: PlaylistID
    ) async throws -> PlaylistEntry {
        guard let playlistIndex = playlists.firstIndex(where: { $0.id == playlistID }) else {
            throw PlaylistPersistenceError.playlistNotFound(playlistID)
        }
        let playlist = playlists[playlistIndex]
        guard let sourceIndex = playlist.entries.firstIndex(where: { $0.id == entryID }) else {
            throw PlaylistPersistenceError.entryNotFound(entryID)
        }
        let source = playlist.entries[sourceIndex]
        let duplicate = PlaylistEntry(media: source.media)
        var entries = playlist.entries
        entries.insert(duplicate, at: sourceIndex + 1)
        var updatedPlaylist = playlist.replacingEntries(
            entries,
            currentEntryID: playlist.currentEntryID
        )
        if let round = playlist.randomRound {
            updatedPlaylist = updatedPlaylist.replacingRandomRound(
                round.addingUnplayed(duplicate.id)
            )
        }
        var updatedPlaylists = playlists
        updatedPlaylists[playlistIndex] = updatedPlaylist
        try await commit(updatedPlaylists, activePlaylistID: activePlaylistID)
        if activePlaylistID == playlistID,
           let sourceNowPlaying = nowPlayingList.entries.first(where: { $0.id == entryID }) {
            var nowPlayingEntries = nowPlayingList.entries
            nowPlayingEntries.insert(
                NowPlayingEntry(id: duplicate.id, media: sourceNowPlaying.media),
                at: sourceIndex + 1
            )
            let currentID = nowPlayingList.currentIndex.flatMap { index in
                nowPlayingList.entries.indices.contains(index) ? nowPlayingList.entries[index].id : nil
            }
            nowPlayingList = NowPlayingList(
                entries: nowPlayingEntries,
                currentIndex: currentID.flatMap { id in
                    nowPlayingEntries.firstIndex(where: { $0.id == id })
                }
            )
        }
        browsingPlaylistID = playlistID
        return duplicate
    }

    public func moveEntry(
        _ entryID: PlaylistEntryID,
        in playlistID: PlaylistID,
        to destination: Int
    ) async throws {
        guard let playlistIndex = playlists.firstIndex(where: { $0.id == playlistID }) else {
            throw PlaylistPersistenceError.playlistNotFound(playlistID)
        }
        let playlist = playlists[playlistIndex]
        guard playlist.entries.indices.contains(destination) else {
            throw PlaylistPersistenceError.invalidDestination(destination)
        }
        guard let source = playlist.entries.firstIndex(where: { $0.id == entryID }) else {
            throw PlaylistPersistenceError.entryNotFound(entryID)
        }
        var entries = playlist.entries
        let moved = entries.remove(at: source)
        entries.insert(moved, at: destination)
        let updatedPlaylist = playlist.replacingEntries(
            entries,
            currentEntryID: playlist.currentEntryID
        )
        var updatedPlaylists = playlists
        updatedPlaylists[playlistIndex] = updatedPlaylist
        try await commit(updatedPlaylists, activePlaylistID: activePlaylistID)
        if activePlaylistID == playlistID {
            reorderNowPlayingEntries(toMatch: entries)
        }
    }

    public func removeEntry(_ entryID: PlaylistEntryID, from playlistID: PlaylistID) async throws {
        guard let playlistIndex = playlists.firstIndex(where: { $0.id == playlistID }) else {
            throw PlaylistPersistenceError.playlistNotFound(playlistID)
        }
        let playlist = playlists[playlistIndex]
        guard let removedIndex = playlist.entries.firstIndex(where: { $0.id == entryID }) else {
            throw PlaylistPersistenceError.entryNotFound(entryID)
        }
        let currentNowPlayingEntry = nowPlayingList.currentIndex.flatMap { index in
            nowPlayingList.entries.indices.contains(index) ? nowPlayingList.entries[index] : nil
        }
        var entries = playlist.entries
        entries.remove(at: removedIndex)
        let removedCurrentEntry = activePlaylistID == playlistID
            && currentNowPlayingEntry?.id == entryID
        let detachedCandidates = removedCurrentEntry
            ? Array(entries.dropFirst(removedIndex)).map(\.id)
            : detachedSuccessorEntryIDs.filter { candidate in
                entries.contains(where: { $0.id == candidate })
            }
        let successorID = entries.first(where: { detachedCandidates.contains($0.id) })?.id
        var updatedPlaylist = playlist.replacingEntries(
            entries,
            currentEntryID: removedCurrentEntry || (activePlaylistID == playlistID && detachedNowPlayingEntry != nil)
                ? successorID : (playlist.currentEntryID == entryID ? nil : playlist.currentEntryID)
        )
        if let round = playlist.randomRound {
            updatedPlaylist = updatedPlaylist.replacingRandomRound(round.removing(entryID))
        }
        var updatedPlaylists = playlists
        updatedPlaylists[playlistIndex] = updatedPlaylist
        try await commit(updatedPlaylists, activePlaylistID: activePlaylistID)
        if case let .recoveryRequired(recoveryEntryID, _) = missingMediaNotice,
           recoveryEntryID == entryID {
            missingMediaNotice = .none
        }

        guard activePlaylistID == playlistID else { return }
        if removedCurrentEntry {
            detachPlayback(currentNowPlayingEntry, successors: detachedCandidates)
        } else if detachedNowPlayingEntry != nil {
            detachedSuccessorEntryIDs = detachedCandidates
        }
        reorderNowPlayingEntries(toMatch: entries)
    }

    public func removeFromSidebar(_ id: PlaylistEntryID, in playlistID: PlaylistID?) async throws -> SidebarRemoval {
        let list = playlists.first { $0.id == playlistID }
        guard list != nil || (playlistID == nil && activePlaylistID == nil) else {
            throw PlaylistPersistenceError.entryNotFound(id)
        }
        var ids = list?.entries.map(\.id) ?? nowPlayingList.entries.map(\.id)
        guard let index = ids.firstIndex(of: id) else { throw PlaylistPersistenceError.entryNotFound(id) }
        ids.remove(at: index)
        let saved = list?.entries[index]
        let queued = playlistID == activePlaylistID ? nowPlayingList.entries.first { $0.id == id } : nil
        let removal = SidebarRemoval(
            id: id, name: queued?.media.url.lastPathComponent
                ?? URL(fileURLWithPath: saved?.media.lastKnownPath ?? "").lastPathComponent,
            playlistID: playlistID, remainingIDs: ids, index: index, saved: saved, queued: queued,
            wasCurrent: playlistID == activePlaylistID ? currentEntry?.id == id : list?.currentEntryID == id,
            randomRound: list?.randomRound,
            roundVersion: playlistID.flatMap { roundVersions[$0] } ?? 0,
            replacementVersion: saved.flatMap { replacementVersions[$0.media.id] } ?? 0,
            successors: detachedSuccessorEntryIDs
        )
        if case let .recovery(recovery) = playbackFailureNotice, recovery.entryID == id,
           recovery.actions.contains(.removeEntryFromList), playlistID == activePlaylistID {
            try await removeFailedEntry()
        } else if let playlistID {
            try await removeEntry(id, from: playlistID)
        } else {
            var entries = nowPlayingList.entries
            let removed = entries.remove(at: index)
            if currentEntry?.id == id {
                detachPlayback(removed, successors: Array(ids.dropFirst(index)))
            } else {
                detachedSuccessorEntryIDs.removeAll { $0 == id }
            }
            let currentID = currentEntry?.id
            nowPlayingList = NowPlayingList(entries: entries, currentIndex: ids.firstIndex { $0 == currentID })
        }
        return removal
    }

    public func undoRemoval(_ removal: SidebarRemoval) async throws {
        // 旧的撤销操作不能把条目插入新打开的正在播放列表，也不能回滚后续排序。
        let active = removal.playlistID == activePlaylistID
        if active {
            guard removal.queued != nil, nowPlayingList.entries.map(\.id) == removal.remainingIDs else { return }
        }
        // 同一个引用可能已经过多次替换。旧会话继续脱离播放，不能写回新文件。
        let replaced = removal.saved.map {
            replacementVersions[$0.media.id, default: 0] != removal.replacementVersion
        } ?? false
        let wasDetached = active && removal.wasCurrent && detachedNowPlayingEntry?.id == removal.id
        let reattach = wasDetached && !replaced
        var queued = removal.queued
        let subtitle = latestSharedSubtitle(for: removal.saved?.playbackPreferences ?? queued?.playbackPreferences)
        if let subtitle, let entry = queued {
            queued = replacingExternalSubtitleReference(subtitle, in: entry)
        }
        if let playlistID = removal.playlistID, let saved = removal.saved {
            guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
            let list = playlists[index]
            guard list.entries.map(\.id) == removal.remainingIDs else { return }
            var entries = list.entries
            let restoredEntry = restoringSharedMedia(
                for: subtitle.map { replacingExternalSubtitleReference($0, in: saved) } ?? saved,
                queued: queued, reset: replaced
            )
            entries.insert(restoredEntry.saved, at: removal.index)
            queued = restoredEntry.queued
            let restoreCurrent = reattach || (!active && removal.wasCurrent && list.currentEntryID == nil)
            var restored = list.replacingEntries(entries, currentEntryID: restoreCurrent ? removal.id : list.currentEntryID)
            if let round = list.randomRound {
                if let original = removal.randomRound, removal.roundVersion == roundVersions[playlistID, default: 0] {
                    restored = restored.replacingRandomRound(round.restoring(removal.id, from: original))
                } else {
                    restored = restored.replacingRandomRound(
                        reattach ? round.recording(removal.id) : round.addingUnplayed(removal.id)
                    )
                }
            }
            var updated = playlists
            updated[index] = restored
            try await commit(updated, activePlaylistID: activePlaylistID)
        }
        guard active, let queued, removal.playlistID == activePlaylistID,
              nowPlayingList.entries.map(\.id) == removal.remainingIDs else { return }
        var entries = nowPlayingList.entries
        entries.insert(queued, at: removal.index)
        let currentID = reattach ? removal.id : currentEntry?.id
        nowPlayingList = NowPlayingList(entries: entries, currentIndex: entries.firstIndex { $0.id == currentID })
        if reattach {
            detachedNowPlayingEntry = nil
            detachedSuccessorEntryIDs = []
        } else if detachedNowPlayingEntry != nil && !wasDetached {
            detachedSuccessorEntryIDs = removal.successors
        }
    }

    private func latestSharedSubtitle(
        for preferences: EntryPlaybackPreferences?
    ) -> PersistentExternalSubtitleReference? {
        guard case let .external(previous) = preferences?.subtitle else { return nil }
        func matching(_ preferences: EntryPlaybackPreferences) -> PersistentExternalSubtitleReference? {
            guard case let .external(current) = preferences.subtitle, current.id == previous.id else { return nil }
            return current
        }
        return playlists.lazy.flatMap(\.entries).map(\.playbackPreferences).compactMap(matching).first
            ?? nowPlayingList.entries.lazy.map(\.playbackPreferences).compactMap(matching).first
    }

    private func restoringSharedMedia(
        for saved: PlaylistEntry, queued: NowPlayingEntry?, reset: Bool
    ) -> (saved: PlaylistEntry, queued: NowPlayingEntry?) {
        // 其他条目可能已重定位或替换同一个文件，撤销不能把旧书签写回。
        guard let latest = playlists.lazy.flatMap(\.entries).first(where: { $0.media.id == saved.media.id })?.media,
              reset || latest != saved.media else { return (saved, queued) }
        let media = localMedia(for: latest, availability: latest.availability)
        return (
            saved.replacingMedia(latest, reset: reset),
            queued?.replacingMedia(media, reset: reset)
        )
    }

    public func deletePlaylist(_ playlistID: PlaylistID, confirmed: Bool) async throws {
        guard playlists.contains(where: { $0.id == playlistID }) else {
            throw PlaylistPersistenceError.playlistNotFound(playlistID)
        }
        let deletesPlayingSource = activePlaylistID == playlistID
        guard !deletesPlayingSource || confirmed else {
            throw PlaylistPersistenceError.deletionConfirmationRequired(playlistID)
        }
        let currentEntry = deletesPlayingSource
            ? (nowPlayingList.currentIndex.flatMap { index in
                nowPlayingList.entries.indices.contains(index) ? nowPlayingList.entries[index] : nil
            } ?? detachedNowPlayingEntry)
            : nil
        let remainingPlaylists = playlists.filter { $0.id != playlistID }
        try await commit(
            remainingPlaylists,
            activePlaylistID: deletesPlayingSource ? nil : activePlaylistID
        )
        roundVersions[playlistID] = nil

        if browsingPlaylistID == playlistID {
            browsingPlaylistID = remainingPlaylists.first?.id
        }
        guard deletesPlayingSource else { return }
        activePlaylistID = nil
        detachPlayback(currentEntry, successors: [])
        nowPlayingList = NowPlayingList()
    }

    private func detachPlayback(_ entry: NowPlayingEntry?, successors: [PlaylistEntryID]) {
        // 已卸载的条目没有正在进行的播放会话，移除后不应再加载。
        let loaded = activeLoadID != nil && pendingLoadPosition == nil
        detachedNowPlayingEntry = loaded ? entry : nil
        detachedSuccessorEntryIDs = detachedNowPlayingEntry == nil ? [] : successors
        pendingLoadPosition = nil
        if detachedNowPlayingEntry == nil {
            resetTimeline(for: nil)
            if state == .paused { state = .stopped }
        }
    }

    public func playEntry(_ entryID: PlaylistEntryID, in playlistID: PlaylistID) async throws {
        // 侧栏直接选片也需要保存离开前的进度。保存后再读取目标列表，
        // 否则同一列表中的旧条目会覆盖刚写入的续播位置。
        guard await saveBeforeChangingEntry() else { return }
        resetAutomaticFailureCycle()
        guard let playlistIndex = playlists.firstIndex(where: { $0.id == playlistID }) else {
            throw PlaylistPersistenceError.playlistNotFound(playlistID)
        }
        let playlist = playlists[playlistIndex]
        guard let currentIndex = playlist.entries.firstIndex(where: { $0.id == entryID }) else {
            throw PlaylistPersistenceError.entryNotFound(entryID)
        }
        let selectedEntry = playlist.entries[currentIndex]
        guard selectedEntry.media.availability != .missing else {
            missingMediaNotice = .recoveryRequired(
                entryID: selectedEntry.id,
                referenceID: selectedEntry.media.id
            )
            return
        }
        missingMediaNotice = .none
        var restoredEntries: [NowPlayingEntry] = []
        var restoredMediaByReferenceID: [LocalMediaReferenceID: LocalMedia] = [:]
        var accessFailuresByReferenceID: [LocalMediaReferenceID: PlaybackFailure] = [:]
        for entry in playlist.entries {
            let media: LocalMedia
            if let restored = restoredMediaByReferenceID[entry.media.id] {
                media = restored
            } else if entry.media.availability == .missing {
                media = missingLocalMedia(for: entry.media)
            } else {
                switch await restoreMedia(entry.media) {
                case let .available(restored):
                    media = restored
                case let .missing(missing):
                    try await markMediaReferenceMissing(entry.media)
                    media = missing
                case let .unreadable(unreadable):
                    media = unreadable
                    accessFailuresByReferenceID[entry.media.id] = .unreadable
                }
                restoredMediaByReferenceID[entry.media.id] = media
            }
            restoredEntries.append(NowPlayingEntry(
                id: entry.id,
                media: media,
                resumePosition: entry.resumePosition,
                isCompleted: entry.isCompleted,
                playbackPreferences: entry.playbackPreferences
            ))
        }
        guard !restoredEntries[currentIndex].isMediaMissing else {
            missingMediaNotice = .recoveryRequired(
                entryID: entryID,
                referenceID: selectedEntry.media.id
            )
            return
        }
        let refreshedPlaylist = playlists.first(where: { $0.id == playlistID }) ?? playlist
        var playingPlaylist = refreshedPlaylist.replacingEntries(
            refreshedPlaylist.entries,
            currentEntryID: entryID
        )
        if playlist.playbackOrder == .random {
            let round = (playlist.randomRound ?? makeRandomRound(for: playingPlaylist))
                .recording(entryID)
            playingPlaylist = playingPlaylist.replacingRandomRound(round)
        }
        var updatedPlaylists = playlists
        updatedPlaylists[playlistIndex] = playingPlaylist
        try await commit(updatedPlaylists, activePlaylistID: playlistID)
        activePlaylistID = playlistID
        playbackRate = playingPlaylist.playbackRate
        browsingPlaylistID = playlistID
        detachedNowPlayingEntry = nil
        detachedSuccessorEntryIDs = []
        nowPlayingList = NowPlayingList(entries: restoredEntries, currentIndex: currentIndex)
        resetTimeline(for: restoredEntries[currentIndex])
        pendingLoadPosition = nil
        if let failure = accessFailuresByReferenceID[selectedEntry.media.id] {
            state = .failed(failure)
            if let recovery = recovery(for: failure) {
                playbackFailureNotice = .recovery(recovery)
            }
            return
        }
        await load(restoredEntries[currentIndex].media)
    }

    public func cancelMissingMediaRecovery() {
        missingMediaNotice = .none
    }

    @discardableResult
    public func relocateMissingMedia(
        referenceID: LocalMediaReferenceID,
        to media: LocalMedia,
        confirmedReplacement: Bool = false
    ) async throws -> MediaRelocationResult {
        let affectedPlaylists = playlists.filter { playlist in
            playlist.entries.contains(where: { $0.media.id == referenceID })
        }
        guard let existingReference = affectedPlaylists.lazy
            .flatMap(\.entries)
            .first(where: { $0.media.id == referenceID })?
            .media else {
            throw PlaylistPersistenceError.mediaReferenceNotFound(referenceID)
        }
        guard let bookmark = media.bookmark else {
            throw PlaylistPersistenceError.missingBookmark(media.url.path)
        }
        let impact = MediaReplacementImpact(
            referenceID: referenceID,
            affectedEntryCount: affectedPlaylists.reduce(0) { count, playlist in
                count + playlist.entries.count(where: { $0.media.id == referenceID })
            },
            affectedPlaylistCount: affectedPlaylists.count
        )
        let isObviousReplacement = mediaReplacementAssessor.isObviousReplacement(
            existing: existingReference,
            candidate: media
        )
        guard !isObviousReplacement || confirmedReplacement else {
            missingMediaNotice = .replacementConfirmationRequired(impact)
            return .confirmationRequired(impact)
        }
        let replacement = PersistentLocalMediaReference(
            id: referenceID,
            bookmark: bookmark,
            lastKnownPath: media.url.path,
            fileIdentity: media.fileIdentity ?? (isObviousReplacement ? nil : existingReference.fileIdentity),
            availability: .available
        )
        let updatedPlaylists = playlists.map { playlist in
            let entries = playlist.entries.map { entry in
                guard entry.media.id == referenceID else { return entry }
                return entry.replacingMedia(replacement, reset: isObviousReplacement)
            }
            return playlist.replacingEntries(entries, currentEntryID: playlist.currentEntryID)
        }
        try await commit(updatedPlaylists, activePlaylistID: activePlaylistID)
        if isObviousReplacement { replacementVersions[referenceID, default: 0] &+= 1 }
        let replacementMedia = LocalMedia(
            url: media.url,
            referenceID: referenceID,
            bookmark: bookmark,
            fileIdentity: replacement.fileIdentity,
            availability: .available
        )
        nowPlayingList = NowPlayingList(
            entries: nowPlayingList.entries.map { entry in
                guard entry.media.referenceID == referenceID else { return entry }
                return entry.replacingMedia(replacementMedia, reset: isObviousReplacement)
            },
            currentIndex: nowPlayingList.currentIndex
        )
        missingMediaNotice = .none
        if let currentEntry, currentEntry.media.referenceID == referenceID {
            pendingLoadPosition = nil
            resetTimeline(for: currentEntry)
            await load(replacementMedia)
        }
        return .relocated
    }

    private func markMediaReferenceMissing(
        _ reference: PersistentLocalMediaReference
    ) async throws {
        let missingReference = PersistentLocalMediaReference(
            id: reference.id,
            bookmark: reference.bookmark,
            lastKnownPath: reference.lastKnownPath,
            fileIdentity: reference.fileIdentity,
            availability: .missing
        )
        try await playlistStore.updateMediaReferences([missingReference])
        let library = PlaylistLibrary(
            playlists: playlists,
            activePlaylistID: activePlaylistID,
            playerVolume: playerVolume,
            isMuted: isMuted,
            seekStep: seekStep
        ).replacingMediaReferences([missingReference])
        playlists = library.playlists
        nowPlayingList = NowPlayingList(
            entries: nowPlayingList.entries.map { entry in
                guard entry.media.referenceID == reference.id else { return entry }
                return NowPlayingEntry(
                    id: entry.id,
                    media: missingLocalMedia(for: missingReference),
                    resumePosition: entry.resumePosition,
                    isCompleted: entry.isCompleted,
                    playbackPreferences: entry.playbackPreferences
                )
            },
            currentIndex: nowPlayingList.currentIndex
        )
    }

    private func missingLocalMedia(
        for reference: PersistentLocalMediaReference
    ) -> LocalMedia {
        localMedia(for: reference, availability: .missing)
    }

    private func localMedia(
        for reference: PersistentLocalMediaReference,
        availability: LocalMediaAvailability? = nil
    ) -> LocalMedia {
        LocalMedia(
            url: URL(fileURLWithPath: reference.lastKnownPath),
            referenceID: reference.id,
            bookmark: reference.bookmark,
            fileIdentity: reference.fileIdentity,
            availability: availability ?? reference.availability
        )
    }

    private enum MediaRestoreOutcome {
        case available(LocalMedia)
        case missing(LocalMedia)
        case unreadable(LocalMedia)
    }

    private func restoreMedia(
        _ reference: PersistentLocalMediaReference
    ) async -> MediaRestoreOutcome {
        do {
            return .available(try await persistentMediaAccess.restore(reference))
        } catch let error as PersistentMediaAccessError {
            switch error {
            case .missing:
                return .missing(missingLocalMedia(for: reference))
            case .unreadable:
                return .unreadable(localMedia(for: reference))
            }
        } catch {
            return .unreadable(localMedia(for: reference))
        }
    }

    @discardableResult
    public func saveNowPlayingList(as requestedName: String) async throws -> Playlist {
        let name = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            persistenceNotice = .failed(messages.playlistNameEmpty())
            throw PlaylistPersistenceError.emptyName
        }
        guard !nowPlayingList.entries.isEmpty else {
            persistenceNotice = .failed(messages.noNowPlayingListToSave())
            throw PlaylistPersistenceError.emptyNowPlayingList
        }

        let entries = try nowPlayingList.entries.map { entry in
            guard let bookmark = entry.media.bookmark else {
                persistenceNotice = .failed(messages.cannotPersistReadOnlyAccess(
                    fileName: entry.media.url.lastPathComponent
                ))
                throw PlaylistPersistenceError.missingBookmark(entry.media.url.path)
            }
            return PlaylistEntry(
                id: entry.id,
                media: PersistentLocalMediaReference(
                    id: entry.media.referenceID,
                    bookmark: bookmark,
                    lastKnownPath: entry.media.url.path,
                    fileIdentity: entry.media.fileIdentity,
                    availability: entry.media.availability
                ),
                resumePosition: entry.resumePosition,
                isCompleted: entry.isCompleted,
                playbackPreferences: entry.playbackPreferences
            )
        }
        let currentEntryID = nowPlayingList.currentIndex.flatMap { index in
            entries.indices.contains(index) ? entries[index].id : nil
        }
        let playlist = Playlist(
            name: name,
            entries: entries,
            currentEntryID: currentEntryID,
            playbackRate: playbackRate
        )

        do {
            try await playlistStore.create(playlist)
            playlists.append(playlist)
            activePlaylistID = playlist.id
            browsingPlaylistID = playlist.id
            persistenceNotice = .saved(name)
            return playlist
        } catch let error as PlaylistStoreError {
            switch error {
            case let .nameAlreadyExists(conflictingName):
                persistenceNotice = .nameAlreadyExists(conflictingName)
            case let .unavailable(message):
                persistenceNotice = .failed(message)
            }
            throw error
        } catch {
            persistenceNotice = .failed(messages.unexpectedPersistenceError())
            throw error
        }
    }

    public func restorePersistentState() async throws {
        do {
            let library = try await playlistStore.loadLibrary()
            playlists = library.playlists
            activePlaylistID = library.activePlaylistID
            playerVolume = library.playerVolume
            isMuted = library.isMuted
            seekStep = library.seekStep
            browsingPlaylistID = library.activePlaylistID ?? library.playlists.first?.id
            guard let activeID = library.activePlaylistID,
                  let activePlaylist = library.playlists.first(where: { $0.id == activeID }) else {
                return
            }
            playbackRate = activePlaylist.playbackRate
            var restoredEntries: [NowPlayingEntry] = []
            var refreshedReferences: [PersistentLocalMediaReference] = []
            var restoredMediaByReferenceID: [LocalMediaReferenceID: LocalMedia] = [:]
            var accessFailuresByReferenceID: [LocalMediaReferenceID: PlaybackFailure] = [:]
            for entry in activePlaylist.entries {
                let media: LocalMedia
                if let restored = restoredMediaByReferenceID[entry.media.id] {
                    media = restored
                } else {
                    switch await restoreMedia(entry.media) {
                    case let .available(restored):
                        media = restored
                    case let .missing(missing):
                        media = missing
                    case let .unreadable(unreadable):
                        media = unreadable
                        accessFailuresByReferenceID[entry.media.id] = .unreadable
                    }
                    restoredMediaByReferenceID[entry.media.id] = media
                }
                if let bookmark = media.bookmark, bookmark != entry.media.bookmark {
                    refreshedReferences.append(PersistentLocalMediaReference(
                        id: entry.media.id,
                        bookmark: bookmark,
                        lastKnownPath: media.url.path,
                        fileIdentity: media.fileIdentity ?? entry.media.fileIdentity,
                        availability: media.availability
                    ))
                } else if media.availability != entry.media.availability {
                    refreshedReferences.append(PersistentLocalMediaReference(
                        id: entry.media.id,
                        bookmark: entry.media.bookmark,
                        lastKnownPath: entry.media.lastKnownPath,
                        fileIdentity: entry.media.fileIdentity,
                        availability: media.availability
                    ))
                }
                restoredEntries.append(NowPlayingEntry(
                    id: entry.id,
                    media: media,
                    resumePosition: entry.resumePosition,
                    isCompleted: entry.isCompleted,
                    playbackPreferences: entry.playbackPreferences
                ))
            }
            try await playlistStore.updateMediaReferences(refreshedReferences)
            if !refreshedReferences.isEmpty {
                playlists = library.replacingMediaReferences(refreshedReferences).playlists
            }
            let currentIndex = activePlaylist.currentEntryID.flatMap { currentID in
                restoredEntries.firstIndex(where: { $0.id == currentID })
            }
            nowPlayingList = NowPlayingList(entries: restoredEntries, currentIndex: currentIndex)
            if currentIndex != nil {
                if let entry = currentEntry {
                    resetTimeline(for: entry)
                    if let failure = accessFailuresByReferenceID[entry.media.referenceID] {
                        state = .failed(failure)
                        pendingLoadPosition = nil
                        if let recovery = recovery(for: failure) {
                            playbackFailureNotice = .recovery(recovery)
                        }
                    } else {
                        state = .paused
                        pendingLoadPosition = .current
                    }
                }
            }
            persistenceNotice = .none
        } catch let error as PlaylistStoreError {
            if case let .unavailable(message) = error {
                persistenceNotice = .failed(message)
            }
            throw error
        } catch {
            persistenceNotice = .failed(messages.unexpectedPersistenceError())
            throw error
        }
    }

    public func play() async {
        if let entry = currentEntry, entry.isMediaMissing {
            missingMediaNotice = .recoveryRequired(
                entryID: entry.id,
                referenceID: entry.media.referenceID
            )
            return
        }
        if case .noPlayableEntries = missingMediaNotice, displayedMedia != nil {
            missingMediaNotice = .none
        }
        if let pendingLoadPosition, let media = displayedMedia {
            if pendingLoadPosition == .beginning {
                position = 0
            }
            lastConfirmedPosition = position
            await load(media)
            return
        }
        await engine.play()
    }

    public func togglePlayback() async {
        guard displayedMedia != nil else { return }
        switch state {
        case .playing:
            await pause()
        case .idle, .paused, .stopped:
            await play()
        case .loading, .failed:
            return
        }
    }

    public func pause() async {
        await persistCurrentState(force: true)
        await engine.pause()
    }

    public func stop() async {
        await persistCurrentState(force: true)
        if activeLoadID == nil, pendingLoadPosition != nil {
            state = .stopped
            return
        }
        prepareForStop()
        await engine.stop()
    }

    private func prepareForStop() {
        pendingLoadPosition = currentEntry == nil ? nil : .current
        detachedNowPlayingEntry = nil
        detachedSuccessorEntryIDs = []
        if currentEntry == nil { resetTimeline(for: nil) }
    }

    public func retryPlaybackFailure() async {
        guard case let .recovery(recovery) = playbackFailureNotice,
              recovery.actions.contains(.retry),
              let entry = currentEntry,
              entry.id == recovery.entryID else { return }
        resetAutomaticFailureCycle()
        if recovery.failure == .unreadable,
           let reference = activePlaylist?.entries.first(where: {
               $0.id == recovery.entryID
           })?.media {
            switch await restoreMedia(reference) {
            case let .available(restored):
                do {
                    let refreshed = try await applyRestoredMedia(restored, for: reference)
                    await load(refreshed)
                } catch {
                    state = .failed(.unreadable)
                    playbackFailureNotice = .recovery(recovery)
                }
            case .missing:
                try? await markMediaReferenceMissing(reference)
                state = .stopped
                missingMediaNotice = .recoveryRequired(
                    entryID: recovery.entryID,
                    referenceID: reference.id
                )
            case .unreadable:
                state = .failed(.unreadable)
                playbackFailureNotice = .recovery(recovery)
            }
            return
        }
        await load(entry.media)
    }

    private func applyRestoredMedia(
        _ media: LocalMedia,
        for reference: PersistentLocalMediaReference
    ) async throws -> LocalMedia {
        let refreshedReference = PersistentLocalMediaReference(
            id: reference.id,
            bookmark: media.bookmark ?? reference.bookmark,
            lastKnownPath: media.url.path,
            fileIdentity: media.fileIdentity ?? reference.fileIdentity,
            availability: .available
        )
        try await playlistStore.updateMediaReferences([refreshedReference])
        let library = PlaylistLibrary(
            playlists: playlists,
            activePlaylistID: activePlaylistID,
            playerVolume: playerVolume,
            isMuted: isMuted,
            seekStep: seekStep
        ).replacingMediaReferences([refreshedReference])
        playlists = library.playlists
        let refreshedMedia = LocalMedia(
            url: media.url,
            referenceID: reference.id,
            bookmark: refreshedReference.bookmark,
            fileIdentity: refreshedReference.fileIdentity,
            availability: .available
        )
        nowPlayingList = NowPlayingList(
            entries: nowPlayingList.entries.map { entry in
                guard entry.media.referenceID == reference.id else { return entry }
                return NowPlayingEntry(
                    id: entry.id,
                    media: refreshedMedia,
                    resumePosition: entry.resumePosition,
                    isCompleted: entry.isCompleted,
                    playbackPreferences: entry.playbackPreferences
                )
            },
            currentIndex: nowPlayingList.currentIndex
        )
        return refreshedMedia
    }

    public func skipPlaybackFailure() async {
        guard case let .recovery(recovery) = playbackFailureNotice,
              recovery.actions.contains(.skip),
              currentEntry?.id == recovery.entryID else { return }
        await next()
    }

    public func removeFailedEntry() async throws {
        guard case let .recovery(recovery) = playbackFailureNotice,
              recovery.actions.contains(.removeEntryFromList),
              let currentIndex = nowPlayingList.currentIndex,
              nowPlayingList.entries.indices.contains(currentIndex),
              nowPlayingList.entries[currentIndex].id == recovery.entryID else { return }

        if let activePlaylistID {
            try await removeEntry(recovery.entryID, from: activePlaylistID)
            detachedNowPlayingEntry = nil
            detachedSuccessorEntryIDs = []
            let selectedEntryID = activePlaylist?.currentEntryID
            let selectedIndex = selectedEntryID.flatMap { entryID in
                nowPlayingList.entries.firstIndex(where: { $0.id == entryID })
            } ?? nowPlayingList.entries.indices.first
            nowPlayingList = NowPlayingList(
                entries: nowPlayingList.entries,
                currentIndex: selectedIndex
            )
        } else {
            var entries = nowPlayingList.entries
            entries.remove(at: currentIndex)
            let selectedIndex = entries.isEmpty ? nil : min(currentIndex, entries.count - 1)
            nowPlayingList = NowPlayingList(entries: entries, currentIndex: selectedIndex)
        }

        // 失败的媒体可能早已卸载，不依赖引擎再次发出停止事件。
        activeLoadID = nil
        prepareForStop()
        if let currentEntry {
            clearMediaDetails()
            resetTimeline(for: currentEntry)
        }
        resetAutomaticFailureCycle()
        state = .stopped
        await engine.stop()
    }

    private var seekUpperBound: TimeInterval {
        if duration > 0 { return duration }
        // 重启后总时长未知，允许在零点与上次确认的位置之间来回定位。
        return pendingLoadPosition == nil ? .greatestFiniteMagnitude : lastConfirmedPosition
    }

    public func seek(to requestedPosition: TimeInterval) async {
        if requestedPosition > position, !canSkipForward { return }
        position = min(max(0, requestedPosition), seekUpperBound)
        if pendingLoadPosition != nil {
            // 媒体已卸载，没有后续进度事件。直接保存用户选择，停在最右端仍应从头重播。
            pendingLoadPosition = duration > 0 && position == duration ? .beginning : .current
            await confirmProgress(forceSave: true)
            return
        }
        pendingSeekTarget = position
        await engine.seek(to: position)
    }

    public func skipForward() async {
        await seek(to: position + seekStep)
    }

    public func skipBackward() async {
        await seek(to: position - seekStep)
    }

    public func setPlaybackRate(_ requestedRate: Double) async {
        let previousRate = playbackRate
        playbackRate = min(max(requestedRate, 0.25), 4)
        await engine.setPlaybackRate(playbackRate)
        if activePlaylistID != nil, !(await persistCurrentState(force: true)) {
            playbackRate = previousRate
            await engine.setPlaybackRate(previousRate)
        }
    }

    public func setPlayerVolume(_ requestedVolume: Double) async {
        let previousVolume = playerVolume
        playerVolume = min(max(requestedVolume, 0), 1)
        await engine.setPlayerVolume(playerVolume)
        if !(await persistCurrentState(force: true)) {
            playerVolume = previousVolume
            await engine.setPlayerVolume(previousVolume)
        }
    }

    public func setMuted(_ muted: Bool) async {
        let wasMuted = isMuted
        isMuted = muted
        await engine.setMuted(muted)
        if !(await persistCurrentState(force: true)) {
            isMuted = wasMuted
            await engine.setMuted(wasMuted)
        }
    }

    public func setSeekStep(_ requestedStep: TimeInterval) async {
        let previousStep = seekStep
        seekStep = min(max(requestedStep, 1), 300)
        if !(await persistCurrentState(force: true)) {
            seekStep = previousStep
        }
    }

    @discardableResult
    public func prepareToTerminate() async -> Bool {
        guard activePlaylistID != nil else { return true }
        return await persistCurrentState(force: true)
    }

    public func selectAudioTrack(_ id: AudioTrackID) async {
        guard let option = availableAudioTracks.first(where: { $0.id == id }) else { return }
        guard await engine.selectAudioTrack(id) else {
            trackNotice = .selectionFailed(messages.cannotSwitchTrack(
                displayName: messages.audioTrackDisplayName(option)
            ))
            return
        }
        trackSelection = TrackSelectionState(
            audioTrackID: id,
            subtitle: trackSelection.subtitle
        )
        let saved = await updateCurrentPreferences { current in
            EntryPlaybackPreferences(audioTrack: option.preference, subtitle: current.subtitle)
        }
        if saved { trackNotice = .none }
    }

    public func selectEmbeddedSubtitle(_ id: EmbeddedSubtitleTrackID) async {
        guard let option = availableEmbeddedSubtitleTracks.first(where: { $0.id == id }) else {
            return
        }
        guard await engine.selectSubtitle(.embedded(id)) else {
            trackNotice = .selectionFailed(messages.cannotSwitchTrack(
                displayName: messages.subtitleTrackDisplayName(option)
            ))
            return
        }
        trackSelection = TrackSelectionState(
            audioTrackID: trackSelection.audioTrackID,
            subtitle: .embedded(id)
        )
        let saved = await updateCurrentPreferences { current in
            EntryPlaybackPreferences(audioTrack: current.audioTrack, subtitle: .embedded(option.preference))
        }
        if saved { trackNotice = .none }
    }

    public func selectExternalSubtitle(_ subtitle: LocalExternalSubtitle) async {
        await applyExternalSubtitle(
            subtitle,
            action: .selectNew
        )
    }

    public func relocateExternalSubtitle(_ subtitle: LocalExternalSubtitle) async {
        guard let referenceID = currentExternalSubtitleReferenceID else {
            trackNotice = .selectionFailed(messages.noExternalSubtitleToRelocate())
            return
        }
        await applyExternalSubtitle(
            subtitle,
            action: .relocate(referenceID)
        )
    }

    private enum ExternalSubtitleAction {
        case selectNew
        case relocate(ExternalSubtitleReferenceID)
    }

    private func applyExternalSubtitle(
        _ subtitle: LocalExternalSubtitle,
        action: ExternalSubtitleAction
    ) async {
        switch await engine.loadExternalSubtitle(subtitle) {
        case .loaded:
            guard let bookmark = subtitle.bookmark else {
                trackNotice = .selectionFailed(messages.cannotPersistExternalSubtitleAccess())
                return
            }
            let referenceID = switch action {
            case .selectNew: ExternalSubtitleReferenceID()
            case let .relocate(referenceID): referenceID
            }
            let reference = PersistentExternalSubtitleReference(
                id: referenceID,
                bookmark: bookmark,
                lastKnownPath: subtitle.url.path
            )
            trackSelection = TrackSelectionState(
                audioTrackID: trackSelection.audioTrackID,
                subtitle: .external(referenceID)
            )
            let saved = switch action {
            case .selectNew:
                await updateCurrentPreferences { current in
                    EntryPlaybackPreferences(
                        audioTrack: current.audioTrack,
                        subtitle: .external(reference)
                    )
                }
            case .relocate:
                await updateExternalSubtitleReference(reference)
            }
            if saved { trackNotice = .none }
        case .missing:
            trackNotice = .externalSubtitleMissing(subtitle.url.lastPathComponent)
        case .damaged:
            trackNotice = .externalSubtitleDamaged(subtitle.url.lastPathComponent)
        }
    }

    public var currentExternalSubtitleReferenceID: ExternalSubtitleReferenceID? {
        guard case let .external(reference) = currentPreferences.subtitle else { return nil }
        return reference.id
    }

    public var preferredExternalSubtitleName: String? {
        guard case let .external(reference) = currentPreferences.subtitle else { return nil }
        return URL(fileURLWithPath: reference.lastKnownPath).lastPathComponent
    }

    public var isPreferredExternalSubtitleActive: Bool {
        guard let referenceID = currentExternalSubtitleReferenceID else { return false }
        return trackSelection.subtitle == .external(referenceID)
    }

    public func disableSubtitles() async {
        guard await engine.selectSubtitle(.off) else {
            trackNotice = .selectionFailed(messages.cannotDisableSubtitles())
            return
        }
        trackSelection = TrackSelectionState(
            audioTrackID: trackSelection.audioTrackID,
            subtitle: .off
        )
        let saved = await updateCurrentPreferences { current in
            EntryPlaybackPreferences(audioTrack: current.audioTrack, subtitle: .off)
        }
        if saved { trackNotice = .none }
    }

    public func playNowPlayingEntry(_ entryID: PlaylistEntryID) async {
        guard let entry = nowPlayingList.entries.first(where: { $0.id == entryID }) else { return }
        if let playlistID = activePlaylistID {
            try? await playEntry(entryID, in: playlistID)
        } else {
            guard !entry.isMediaMissing else { return }
            resetAutomaticFailureCycle()
            await persistCurrentState(force: true)
            guard activePlaylistID == nil,
                  let index = nowPlayingList.entries.firstIndex(where: { $0.id == entryID && !$0.isMediaMissing })
            else { return }
            await move(to: index)
        }
    }

    public func next() async {
        guard await saveBeforeChangingEntry() else { return }
        resetAutomaticFailureCycle()
        if activePlaylist?.playbackOrder == .random {
            await advanceRandom(stopEngineAtBoundary: true)
            return
        }
        await move(by: 1)
    }

    public func previous() async {
        guard await saveBeforeChangingEntry() else { return }
        resetAutomaticFailureCycle()
        if let playlist = activePlaylist,
           playlist.playbackOrder == .random,
           let currentEntryID = currentEntry?.id,
           let historyIndex = playlist.randomRound?.playedEntryIDs.firstIndex(of: currentEntryID),
           historyIndex > 0,
           let destination = nowPlayingList.entries.firstIndex(where: {
               $0.id == playlist.randomRound?.playedEntryIDs[historyIndex - 1]
           }) {
            await move(to: destination, automaticallySelected: true)
            return
        }
        await move(by: -1)
    }

    private func move(by offset: Int) async {
        guard let currentIndex = nowPlayingList.currentIndex else {
            await engine.stop()
            return
        }
        let indices: any Sequence<Int> = offset >= 0
            ? AnySequence((currentIndex + 1)..<nowPlayingList.entries.count)
            : AnySequence(stride(from: currentIndex - 1, through: 0, by: -1))
        guard let destination = indices.first(where: {
            !nowPlayingList.entries[$0].isMediaMissing
        }) else {
            reportMissingProgressionBoundary()
            await engine.stop()
            return
        }
        await move(to: destination, automaticallySelected: true)
    }

    private func move(to index: Int, automaticallySelected: Bool = false) async {
        guard nowPlayingList.entries.indices.contains(index) else {
            await engine.stop()
            return
        }
        if case .noPlayableEntries = missingMediaNotice { missingMediaNotice = .none }
        detachedNowPlayingEntry = nil
        detachedSuccessorEntryIDs = []
        nowPlayingList = NowPlayingList(entries: nowPlayingList.entries, currentIndex: index)
        let entry = nowPlayingList.entries[index]
        resetTimeline(for: entry)
        await load(entry.media, automaticallySelected: automaticallySelected)
        await persistCurrentState(force: true)
    }

    private enum DecodingPreference {
        case hardwarePreferred
        case softwareOnly
    }

    private func load(_ media: LocalMedia, automaticallySelected: Bool = false) async {
        // 重启后，播放、重定位和重试都可能首次加载预选后继，此时才计入随机历史。
        if let playlist = activePlaylist, playlist.playbackOrder == .random,
           let entryID = currentEntry?.id,
           playlist.randomRound?.playedEntryIDs.contains(entryID) != true {
            let round = playlist.randomRound ?? makeRandomRound(for: playlist)
            // 写入失败时仍可用播放键重试，等引擎接管这次加载后再清除待加载状态。
            if pendingLoadPosition == nil { pendingLoadPosition = .current }
            guard await recordRandomSelection(entryID, in: round),
                  currentEntry?.id == entryID else { return }
        }
        await startLoad(
            media,
            automaticallySelected: automaticallySelected,
            decodingPreference: .hardwarePreferred
        )
    }

    private func startLoad(
        _ media: LocalMedia,
        automaticallySelected: Bool,
        decodingPreference: DecodingPreference
    ) async {
        nextLoadID &+= 1
        let loadID = PlaybackLoadID(rawValue: nextLoadID)
        activeLoadID = loadID
        pendingLoadPosition = nil
        automaticLoadIDs.removeAll(keepingCapacity: true)
        softwareDecodingLoadIDs.removeAll(keepingCapacity: true)
        if automaticallySelected {
            automaticLoadIDs.insert(loadID)
        }
        switch decodingPreference {
        case .hardwarePreferred:
            clearMediaDetails()
            playbackFailureNotice = .none
            await engine.load(media, loadID: loadID)
        case .softwareOnly:
            softwareDecodingLoadIDs.insert(loadID)
            state = .loading
            playbackFailureNotice = .none
            playbackQualityNotice = .softwareDecodingFallback
            await engine.loadUsingSoftwareDecoding(media, loadID: loadID)
        }
        guard activeLoadID == loadID else { return }
        await engine.setPlaybackRate(playbackRate)
        await engine.setPlayerVolume(playerVolume)
        await engine.setMuted(isMuted)
        await engine.seek(to: position)
    }

    private func receive(_ event: PlaybackEngineEvent) async {
        switch event {
        case let .playbackStateChanged(state, loadID):
            guard loadID == activeLoadID else { return }
            if state == .failed(.decoderInitializationFailed),
               !softwareDecodingLoadIDs.contains(loadID),
               let entry = currentEntry {
                await retryUsingSoftwareDecoding(entry.media, failedLoadID: loadID)
                return
            }
            if case .failed = state, pendingSeekTarget != nil {
                position = lastConfirmedPosition
                pendingSeekTarget = nil
            }
            self.state = state
            if case let .failed(failure) = state {
                let wasAutomaticallySelected = automaticLoadIDs.remove(loadID) != nil
                softwareDecodingLoadIDs.remove(loadID)
                // 恢复操作属于报错时的条目。等待保存期间，用户可能已打开其他文件。
                let recovery = recovery(for: failure)
                if !wasAutomaticallySelected, let recovery {
                    playbackFailureNotice = .recovery(recovery)
                }
                await persistCurrentState(force: true)
                guard let recovery, activeLoadID == loadID, currentEntry?.id == recovery.entryID else { return }

                if failure == .unreadable,
                   let reference = activePlaylist?.entries.first(where: {
                       $0.id == recovery.entryID
                   })?.media {
                    do {
                        try await markMediaReferenceMissing(reference)
                    } catch {
                        if activeLoadID == loadID { self.state = .stopped }
                        return
                    }
                    guard activeLoadID == loadID, currentEntry?.id == recovery.entryID else { return }
                    if !wasAutomaticallySelected {
                        missingMediaNotice = .recoveryRequired(
                            entryID: recovery.entryID,
                            referenceID: reference.id
                        )
                    }
                }

                guard wasAutomaticallySelected else { return }
                if !automaticFailures.contains(where: { $0.entryID == recovery.entryID }) {
                    automaticFailures.append(recovery)
                }
                if activePlaylist?.playbackOrder == .random {
                    let removed = await removeFailedRandomSelection(recovery.entryID)
                    guard activeLoadID == loadID, currentEntry?.id == recovery.entryID else { return }
                    guard removed else {
                        self.state = .stopped
                        return
                    }
                    await advanceRandom()
                } else {
                    await advanceSequentialAutomatically()
                }
                return
            }
            if state == .stopped {
                activeLoadID = nil
                prepareForStop()
            }
            switch state {
            case .playing, .paused:
                resetAutomaticFailureCycle()
                automaticLoadIDs.remove(loadID)
            default:
                break
            }
        case let .timelineChanged(newPosition, newDuration, loadID):
            guard loadID == activeLoadID else { return }
            if let pendingSeekTarget,
               abs(newPosition - pendingSeekTarget) >= 0.5 {
                duration = max(0, newDuration)
                return
            }
            position = max(0, newPosition)
            duration = max(0, newDuration)
            lastConfirmedPosition = position
            await confirmProgress(forceSave: pendingSeekTarget != nil)
        case .settingsChanged:
            break
        case let .playbackEnded(loadID):
            guard loadID == activeLoadID else { return }
            activeLoadID = nil
            pendingSeekTarget = nil
            // 最后一次进度回调可能早于片尾。自然结束后展示完整时长，重播由下一次加载决定。
            if duration > 0 {
                position = duration
                lastConfirmedPosition = duration
            }
            resetAutomaticFailureCycle()
            automaticLoadIDs.remove(loadID)
            if detachedNowPlayingEntry != nil {
                let successors = Set(detachedSuccessorEntryIDs)
                detachedNowPlayingEntry = nil
                detachedSuccessorEntryIDs = []
                if activePlaylist?.playbackOrder == .random {
                    await advanceRandom(preferring: successors)
                } else {
                    await advanceSequentialAutomatically(afterRemoval: successors)
                }
                if displayedMedia == nil { resetTimeline(for: nil) }
                return
            }
            updateCurrentEntryProgress(resumePosition: nil, isCompleted: true)
            let saved = await saveBeforeChangingEntry()
            guard activeLoadID == nil else { return }
            pendingLoadPosition = .beginning
            guard saved, let currentIndex = nowPlayingList.currentIndex else {
                state = .stopped
                return
            }
            if activePlaylist?.repeatMode == .entry {
                await move(to: currentIndex, automaticallySelected: true)
                return
            }
            if activePlaylist?.playbackOrder == .random {
                await advanceRandom()
                return
            }
            await advanceSequentialAutomatically()
        case let .trackCatalogChanged(catalog, loadID):
            guard loadID == activeLoadID else { return }
            await applyTrackCatalog(catalog)
        case let .mediaPresentationChanged(presentation, loadID):
            guard loadID == activeLoadID else { return }
            mediaPresentation = presentation
            classifySoftwareDecodingQuality(using: presentation)
        }
    }

    private func retryUsingSoftwareDecoding(
        _ media: LocalMedia,
        failedLoadID: PlaybackLoadID
    ) async {
        let wasAutomaticallySelected = automaticLoadIDs.remove(failedLoadID) != nil
        await startLoad(
            media,
            automaticallySelected: wasAutomaticallySelected,
            decodingPreference: .softwareOnly
        )
    }

    private func recovery(for failure: PlaybackFailure) -> PlaybackFailureRecovery? {
        guard let entry = currentEntry else {
            return nil
        }
        let actions: [PlaybackFailureRecoveryAction] = switch failure {
        case .unreadable, .corrupted, .decoderInitializationFailed:
            [.retry, .revealInFinder, .removeEntryFromList, .skip]
        case .unsupported:
            [.revealInFinder, .removeEntryFromList, .skip]
        case .engineUnavailable:
            [.retry]
        }
        return PlaybackFailureRecovery(
            failure: failure,
            entryID: entry.id,
            mediaURL: entry.media.url,
            actions: actions
        )
    }

    private func resetAutomaticFailureCycle() {
        automaticFailures = []
        playbackFailureNotice = .none
    }

    private func reportAutomaticFailureBoundary() {
        if automaticFailures.isEmpty {
            reportMissingProgressionBoundary()
        } else {
            playbackFailureNotice = .exhausted(automaticFailures)
        }
    }

    private func classifySoftwareDecodingQuality(
        using presentation: PlaybackMediaPresentation
    ) {
        guard playbackQualityNotice == .softwareDecodingFallback,
              presentation.kind == .video,
              let dimensions = presentation.videoDimensions else { return }
        let width = dimensions.width
        let height = dimensions.height
        if width >= 3_840 || height >= 2_160 {
            playbackQualityNotice = .softwareDecodingFallbackFor4K
        } else if width <= 1_920, height <= 1_080 {
            playbackQualityNotice = .softwareDecodingFallbackRequiresFullQualityGate
        }
    }

    private var currentEntry: NowPlayingEntry? {
        guard let index = nowPlayingList.currentIndex,
              nowPlayingList.entries.indices.contains(index) else { return nil }
        return nowPlayingList.entries[index]
    }

    private var activePlaylist: Playlist? {
        guard let activePlaylistID else { return nil }
        return playlists.first(where: { $0.id == activePlaylistID })
    }

    private func makeRandomRound(for playlist: Playlist) -> RandomPlaybackRound {
        let entryIDs = playlist.entries.map(\.id)
        // 当前项脱离后，列表预选的后继还没有播放过。
        let playingID = playlist.id == activePlaylistID ? currentEntry?.id : playlist.currentEntryID
        guard let currentEntryID = playingID,
              entryIDs.contains(currentEntryID) else {
            return RandomPlaybackRound(order: randomizer.shuffled(entryIDs))
        }
        return RandomPlaybackRound(
            order: [currentEntryID] + randomizer.shuffled(entryIDs.filter { $0 != currentEntryID }),
            playedEntryIDs: [currentEntryID]
        )
    }

    private func advanceSequentialAutomatically(afterRemoval successors: Set<PlaylistEntryID>? = nil) async {
        let entries = nowPlayingList.entries
        let failedEntryIDs = Set(automaticFailures.map(\.entryID))
        func playable(_ index: Int) -> Bool {
            !entries[index].isMediaMissing && !failedEntryIDs.contains(entries[index].id)
        }
        let forward: Int?
        if let successors {
            forward = entries.indices.first { successors.contains(entries[$0].id) && playable($0) }
        } else if let currentIndex = nowPlayingList.currentIndex {
            forward = ((currentIndex + 1)..<entries.count).first(where: playable)
        } else {
            state = .stopped
            return
        }
        let wrapped = activePlaylist?.repeatMode == .playlist ? entries.indices.first(where: playable) : nil
        guard let destination = forward ?? wrapped else {
            state = .stopped
            reportAutomaticFailureBoundary()
            return
        }
        await move(to: destination, automaticallySelected: true)
    }

    private func advanceRandom(
        stopEngineAtBoundary: Bool = false,
        preferring successors: Set<PlaylistEntryID> = []
    ) async {
        guard let playlist = activePlaylist else {
            state = .stopped
            return
        }
        let playableIDs = Set(playlist.entries.lazy.filter {
            $0.media.availability != .missing
        }.map(\.id))
        let failedEntryIDs = Set(automaticFailures.map(\.entryID))
        var round = playlist.randomRound ?? makeRandomRound(for: playlist)
        let eligibleIDs = playableIDs.subtracting(failedEntryIDs)
        let unplayed = eligibleIDs.subtracting(round.playedEntryIDs)
        // 脱离项结束后优先接续原位置之后的条目，同时遵守本轮已播放历史。
        let preferred = successors.intersection(unplayed)
        var candidate = preferred.isEmpty ? nil : playlist.entries.first { preferred.contains($0.id) }?.id
        if candidate == nil {
            candidate = round.order.first(where: unplayed.contains)
        }
        let startsNewRound = candidate == nil && playlist.repeatMode == .playlist && !eligibleIDs.isEmpty
        if startsNewRound {
            round = RandomPlaybackRound(
                order: randomizer.shuffled(playlist.entries.map(\.id))
            )
            candidate = round.order.first(where: eligibleIDs.contains)
        }
        guard let candidate else {
            state = .stopped
            reportAutomaticFailureBoundary()
            if stopEngineAtBoundary {
                await engine.stop()
            }
            return
        }
        guard await recordRandomSelection(candidate, in: round, startsNewRound: startsNewRound),
              let destination = nowPlayingList.entries.firstIndex(where: { $0.id == candidate }) else { return }
        await move(to: destination, automaticallySelected: true)
    }

    private func recordRandomSelection(
        _ candidate: PlaylistEntryID, in round: RandomPlaybackRound, startsNewRound: Bool = false
    ) async -> Bool {
        guard let activePlaylistID,
              let index = playlists.firstIndex(where: { $0.id == activePlaylistID }) else { return false }
        let sourceLoadID = activeLoadID
        var updatedPlaylists = playlists
        updatedPlaylists[index] = playlists[index].replacingProgression(
            currentEntryID: candidate,
            randomRound: round.recording(candidate)
        )
        do {
            try await commit(updatedPlaylists, activePlaylistID: activePlaylistID)
            if startsNewRound { roundVersions[activePlaylistID, default: 0] &+= 1 }
        } catch {
            if sourceLoadID == activeLoadID { state = .stopped }
            return false
        }
        return sourceLoadID == activeLoadID && self.activePlaylistID == activePlaylistID
    }

    private func reportMissingProgressionBoundary() {
        switch missingMediaNotice {
        case .recoveryRequired, .replacementConfirmationRequired:
            // 自动推进不能替用户关闭另一个文件的恢复或替换确认框。
            return
        case .none, .noPlayableEntries:
            let count = missingMediaCount
            missingMediaNotice = count > 0 ? .noPlayableEntries(missingCount: count) : .none
        }
    }

    private func removeFailedRandomSelection(_ entryID: PlaylistEntryID) async -> Bool {
        guard let activePlaylistID,
              let playlistIndex = playlists.firstIndex(where: { $0.id == activePlaylistID }),
              let round = playlists[playlistIndex].randomRound else {
            return true
        }
        let playlist = playlists[playlistIndex]
        var updatedPlaylists = playlists
        updatedPlaylists[playlistIndex] = playlist.replacingRandomRound(
            round.removingFailedSelection(entryID)
        )
        do {
            try await commit(updatedPlaylists, activePlaylistID: activePlaylistID)
            return true
        } catch {
            return false
        }
    }

    private var resumePosition: TimeInterval? {
        PlaylistEntry.validResumePosition(position, isCompleted: isAtCompletionThreshold)
    }

    private var isAtCompletionThreshold: Bool {
        guard duration > 0 else { return false }
        return duration - position <= min(30, duration * 0.05)
    }

    private func clearMediaDetails() {
        availableAudioTracks = []
        availableEmbeddedSubtitleTracks = []
        trackSelection = TrackSelectionState()
        trackNotice = .none
        mediaPresentation = nil
        playbackQualityNotice = .none
    }

    private func resetTimeline(for entry: NowPlayingEntry?) {
        if entry == nil { clearMediaDetails() }
        let saved = entry.flatMap { PlaylistEntry.validResumePosition($0.resumePosition, isCompleted: $0.isCompleted) }
        position = saved ?? 0
        lastConfirmedPosition = position
        duration = 0
        lastPersistedPosition = saved
        lastProgressSaveTime = timeSource.now
        pendingSeekTarget = nil
    }

    private func confirmProgress(forceSave: Bool) async {
        pendingSeekTarget = nil
        let wasCompleted = currentEntry?.isCompleted ?? false
        let completed = isAtCompletionThreshold
        updateCurrentEntryProgress(resumePosition: resumePosition, isCompleted: completed)
        await persistCurrentState(force: forceSave || (completed && !wasCompleted))
    }

    private func updateCurrentEntryProgress(
        resumePosition: TimeInterval?,
        isCompleted: Bool
    ) {
        guard let index = nowPlayingList.currentIndex,
              nowPlayingList.entries.indices.contains(index) else { return }
        var entries = nowPlayingList.entries
        let entry = entries[index]
        entries[index] = NowPlayingEntry(
            id: entry.id,
            media: entry.media,
            resumePosition: resumePosition,
            isCompleted: isCompleted,
            playbackPreferences: entry.playbackPreferences
        )
        nowPlayingList = NowPlayingList(entries: entries, currentIndex: index)
    }

    private func saveBeforeChangingEntry() async -> Bool {
        // 正在播放列表和脱离列表的播放项没有需要写回的命名条目。
        guard activePlaylistID != nil, currentEntry != nil else { return true }
        return await persistCurrentState(force: true)
    }

    @discardableResult
    private func persistCurrentState(force: Bool) async -> Bool {
        let completed = currentEntry?.isCompleted ?? false
        let candidate: TimeInterval?
        if pendingSeekTarget != nil {
            candidate = completed ? nil : currentEntry?.resumePosition
        } else {
            candidate = completed ? nil : resumePosition
        }
        let crossedPeriodicBoundary = candidate.map { position in
            guard let lastPersistedPosition else { return true }
            return position != lastPersistedPosition && timeSource.now - lastProgressSaveTime >= 5
        } ?? false
        guard force || crossedPeriodicBoundary else { return true }

        let snapshot = PlaybackPersistenceSnapshot(
            playlistID: activePlaylistID,
            entryID: currentEntry?.id,
            resumePosition: candidate,
            isCompleted: completed,
            playbackRate: playbackRate,
            playerVolume: playerVolume,
            isMuted: isMuted,
            seekStep: seekStep
        )
        do {
            try await playlistStore.savePlaybackSnapshot(snapshot)
            lastPersistedPosition = candidate
            lastProgressSaveTime = timeSource.now
            applySnapshotLocally(snapshot)
            if case .failed = persistenceNotice {
                persistenceNotice = .none
            }
            return true
        } catch let error as PlaylistStoreError {
            if case let .unavailable(message) = error {
                persistenceNotice = .failed(message)
            }
            return false
        } catch {
            persistenceNotice = .failed(messages.unexpectedPersistenceError())
            return false
        }
    }

    private func applySnapshotLocally(_ snapshot: PlaybackPersistenceSnapshot) {
        playlists = PlaylistLibrary(
            playlists: playlists,
            activePlaylistID: activePlaylistID,
            playerVolume: playerVolume,
            isMuted: isMuted,
            seekStep: seekStep
        ).applying(snapshot).playlists
    }

    private func applyTrackCatalog(_ catalog: TrackCatalog) async {
        availableAudioTracks = catalog.audioTracks
        availableEmbeddedSubtitleTracks = catalog.embeddedSubtitleTracks
        let preferences = currentPreferences

        let preferredAudio = preferences.audioTrack.flatMap { preference in
            catalog.audioTracks.first(where: { $0.preference == preference })
        }
        let defaultAudio = defaultAudioTrack(in: catalog.audioTracks)
        var selectedAudio: AudioTrackOption?
        if let preferredAudio, await engine.selectAudioTrack(preferredAudio.id) {
            selectedAudio = preferredAudio
        } else if let defaultAudio,
                  defaultAudio.id != preferredAudio?.id,
                  await engine.selectAudioTrack(defaultAudio.id) {
            selectedAudio = defaultAudio
            if preferences.audioTrack != nil {
                trackNotice = .preferenceUnavailable(
                    messages.audioTrackFallback(
                        displayName: messages.audioTrackDisplayName(defaultAudio)
                    )
                )
            }
        } else if preferences.audioTrack != nil {
            trackNotice = .preferenceUnavailable(messages.noAudioTrackFallback())
        }
        if let selectedAudio {
            trackSelection = TrackSelectionState(
                audioTrackID: selectedAudio.id,
                subtitle: trackSelection.subtitle
            )
        }

        switch preferences.subtitle {
        case let .embedded(preference):
            if let preferred = catalog.embeddedSubtitleTracks.first(where: {
                $0.preference == preference
            }), await engine.selectSubtitle(.embedded(preferred.id)) {
                setSelectedSubtitle(.embedded(preferred.id))
            } else {
                await applyDefaultSubtitle(catalog, selectedAudio: selectedAudio)
                let fallbackName = selectedSubtitleName(in: catalog) ?? messages.subtitlesOff()
                trackNotice = .preferenceUnavailable(messages.subtitleFallback(
                    displayName: fallbackName
                ))
            }
        case let .external(reference):
            do {
                let subtitle = try await externalSubtitleAccess.restore(reference)
                switch await engine.loadExternalSubtitle(subtitle) {
                case .loaded:
                    setSelectedSubtitle(.external(reference.id))
                case .missing:
                    await fallBackFromExternalSubtitle(
                        reference: reference,
                        catalog: catalog,
                        selectedAudio: selectedAudio,
                        damaged: false
                    )
                case .damaged:
                    await fallBackFromExternalSubtitle(
                        reference: reference,
                        catalog: catalog,
                        selectedAudio: selectedAudio,
                        damaged: true
                    )
                }
            } catch {
                await fallBackFromExternalSubtitle(
                    reference: reference,
                    catalog: catalog,
                    selectedAudio: selectedAudio,
                    damaged: false
                )
            }
        case .automatic:
            await applyDefaultSubtitle(catalog, selectedAudio: selectedAudio)
        case .off:
            if await engine.selectSubtitle(.off) {
                setSelectedSubtitle(.off)
            } else {
                trackNotice = .selectionFailed(messages.cannotRestoreSubtitlesOff())
            }
        }
    }

    private func fallBackFromExternalSubtitle(
        reference: PersistentExternalSubtitleReference,
        catalog: TrackCatalog,
        selectedAudio: AudioTrackOption?,
        damaged: Bool
    ) async {
        await applyDefaultSubtitle(catalog, selectedAudio: selectedAudio)
        let name = URL(fileURLWithPath: reference.lastKnownPath).lastPathComponent
        trackNotice = damaged
            ? .externalSubtitleDamaged(name)
            : .externalSubtitleMissing(name)
    }

    private func applyDefaultSubtitle(
        _ catalog: TrackCatalog,
        selectedAudio: AudioTrackOption?
    ) async {
        let selected: EmbeddedSubtitleTrackOption?
        switch defaultTrackRules.subtitleAutoPolicy {
        case .never:
            selected = nil
        case .always:
            if let forced = catalog.embeddedSubtitleTracks.first(where: { $0.isForced }) {
                selected = forced
            } else {
                selected = preferredSubtitle(in: catalog.embeddedSubtitleTracks)
                    ?? catalog.embeddedSubtitleTracks.first(where: { $0.isDefault })
                    ?? catalog.embeddedSubtitleTracks.first
            }
        case .automatic:
            if let forced = catalog.embeddedSubtitleTracks.first(where: { $0.isForced }) {
                selected = forced
            } else {
                let audioMatchesPreference = selectedAudio.map { audio in
                    language(audio.languageCode, matchesAny: defaultTrackRules.preferredAudioLanguages)
                } ?? false
                selected = audioMatchesPreference
                    ? nil
                    : preferredSubtitle(in: catalog.embeddedSubtitleTracks)
            }
        }

        let engineSelection = selected.map { SubtitleSelection.embedded($0.id) } ?? .off
        if await engine.selectSubtitle(engineSelection) {
            let activeSelection = selected.map { ActiveSubtitleSelection.embedded($0.id) } ?? .off
            setSelectedSubtitle(activeSelection)
        }
    }

    private func defaultAudioTrack(in tracks: [AudioTrackOption]) -> AudioTrackOption? {
        for languageCode in defaultTrackRules.preferredAudioLanguages {
            if let match = tracks.first(where: { language($0.languageCode, matches: languageCode) }) {
                return match
            }
        }
        return tracks.first(where: { $0.isDefault }) ?? tracks.first
    }

    private func preferredSubtitle(
        in tracks: [EmbeddedSubtitleTrackOption]
    ) -> EmbeddedSubtitleTrackOption? {
        for languageCode in defaultTrackRules.preferredSubtitleLanguages {
            if let match = tracks.first(where: { language($0.languageCode, matches: languageCode) }) {
                return match
            }
        }
        return nil
    }

    private func language(_ actual: String?, matches expected: String) -> Bool {
        guard let actual else { return false }
        guard let actualIdentity = languageIdentity(actual),
              let expectedIdentity = languageIdentity(expected) else {
            return normalizedLanguage(actual) == normalizedLanguage(expected)
        }
        guard actualIdentity.languageCode == expectedIdentity.languageCode else {
            return false
        }
        if let actualScript = actualIdentity.scriptCode,
           let expectedScript = expectedIdentity.scriptCode {
            return actualScript == expectedScript
        }
        return true
    }

    private func language(_ actual: String?, matchesAny expected: [String]) -> Bool {
        expected.contains { language(actual, matches: $0) }
    }

    private func normalizedLanguage(_ value: String) -> String {
        value.replacingOccurrences(of: "_", with: "-").lowercased()
    }

    private func languageIdentity(_ value: String) -> (
        languageCode: String,
        scriptCode: String?
    )? {
        let normalized = normalizedLanguage(value)
        let components = normalized.split(separator: "-", omittingEmptySubsequences: false)
        guard let primary = components.first, !primary.isEmpty else { return nil }
        let terminologyPrimary = Self.bibliographicLanguageAliases[String(primary)]
            ?? String(primary)
        let identifier = ([terminologyPrimary] + components.dropFirst().map(String.init))
            .joined(separator: "-")
        let language = Locale.Language(identifier: identifier)
        guard let languageCode = language.languageCode?.identifier.lowercased() else {
            return nil
        }
        return (
            languageCode: languageCode,
            scriptCode: language.script?.identifier.lowercased()
        )
    }

    private static let bibliographicLanguageAliases = [
        "alb": "sqi", "arm": "hye", "baq": "eus", "bur": "mya",
        "chi": "zho", "cze": "ces", "dut": "nld", "fre": "fra",
        "ger": "deu", "gre": "ell", "ice": "isl", "mac": "mkd",
        "mao": "mri", "may": "msa", "per": "fas", "rum": "ron",
        "slo": "slk", "tib": "bod", "wel": "cym",
    ]

    private var currentPreferences: EntryPlaybackPreferences {
        guard let index = nowPlayingList.currentIndex,
              nowPlayingList.entries.indices.contains(index) else {
            return EntryPlaybackPreferences()
        }
        return nowPlayingList.entries[index].playbackPreferences
    }

    @discardableResult
    private func updateCurrentPreferences(
        _ update: (EntryPlaybackPreferences) -> EntryPlaybackPreferences
    ) async -> Bool {
        guard let index = nowPlayingList.currentIndex,
              nowPlayingList.entries.indices.contains(index) else { return false }
        var entries = nowPlayingList.entries
        let entry = entries[index]
        let updatedPreferences = update(entry.playbackPreferences)
        if let activePlaylistID {
            do {
                try await playlistStore.updateEntryPlaybackPreferences(
                    playlistID: activePlaylistID,
                    entryID: entry.id,
                    preferences: updatedPreferences
                )
            } catch {
                trackNotice = .selectionFailed(
                    messages.cannotSaveEntryPreference()
                )
                return false
            }
        }
        entries[index] = NowPlayingEntry(
            id: entry.id,
            media: entry.media,
            resumePosition: entry.resumePosition,
            isCompleted: entry.isCompleted,
            playbackPreferences: updatedPreferences
        )
        nowPlayingList = NowPlayingList(entries: entries, currentIndex: index)
        if let activePlaylistID,
           let playlistIndex = playlists.firstIndex(where: { $0.id == activePlaylistID }),
           let entryIndex = playlists[playlistIndex].entries.firstIndex(where: {
               $0.id == entry.id
           }) {
            let playlist = playlists[playlistIndex]
            var persistentEntries = playlist.entries
            let persistentEntry = persistentEntries[entryIndex]
            persistentEntries[entryIndex] = PlaylistEntry(
                id: persistentEntry.id,
                media: persistentEntry.media,
                resumePosition: persistentEntry.resumePosition,
                isCompleted: persistentEntry.isCompleted,
                playbackPreferences: updatedPreferences
            )
            playlists[playlistIndex] = playlist.replacingEntries(
                persistentEntries,
                currentEntryID: playlist.currentEntryID
            )
        }
        return true
    }

    private func updateExternalSubtitleReference(
        _ reference: PersistentExternalSubtitleReference
    ) async -> Bool {
        if activePlaylistID != nil {
            do {
                try await playlistStore.updateExternalSubtitleReferences([reference])
            } catch {
                trackNotice = .selectionFailed(
                    messages.cannotSaveSubtitleRelocation()
                )
                return false
            }
        }
        nowPlayingList = NowPlayingList(
            entries: nowPlayingList.entries.map {
                replacingExternalSubtitleReference(reference, in: $0)
            },
            currentIndex: nowPlayingList.currentIndex
        )
        playlists = playlists.map { playlist in
            playlist.replacingEntries(
                playlist.entries.map { entry in
                    replacingExternalSubtitleReference(reference, in: entry)
                },
                currentEntryID: playlist.currentEntryID
            )
        }
        return true
    }

    private func replacingExternalSubtitleReference(
        _ reference: PersistentExternalSubtitleReference,
        in entry: NowPlayingEntry
    ) -> NowPlayingEntry {
        guard case let .external(existing) = entry.playbackPreferences.subtitle,
              existing.id == reference.id else { return entry }
        return NowPlayingEntry(
            id: entry.id,
            media: entry.media,
            resumePosition: entry.resumePosition,
            isCompleted: entry.isCompleted,
            playbackPreferences: EntryPlaybackPreferences(
                audioTrack: entry.playbackPreferences.audioTrack,
                subtitle: .external(reference)
            )
        )
    }

    private func replacingExternalSubtitleReference(
        _ reference: PersistentExternalSubtitleReference,
        in entry: PlaylistEntry
    ) -> PlaylistEntry {
        guard case let .external(existing) = entry.playbackPreferences.subtitle,
              existing.id == reference.id else { return entry }
        return PlaylistEntry(
            id: entry.id,
            media: entry.media,
            resumePosition: entry.resumePosition,
            isCompleted: entry.isCompleted,
            playbackPreferences: EntryPlaybackPreferences(
                audioTrack: entry.playbackPreferences.audioTrack,
                subtitle: .external(reference)
            )
        )
    }

    private func setSelectedSubtitle(_ selection: ActiveSubtitleSelection) {
        trackSelection = TrackSelectionState(
            audioTrackID: trackSelection.audioTrackID,
            subtitle: selection
        )
    }

    private func selectedSubtitleName(in catalog: TrackCatalog) -> String? {
        guard case let .embedded(id) = trackSelection.subtitle else { return nil }
        return catalog.embeddedSubtitleTracks.first(where: { $0.id == id }).map(
            messages.subtitleTrackDisplayName
        )
    }

    private func appendMedia(
        _ mediaItems: [LocalMedia],
        refreshing refreshedMediaItems: [LocalMedia] = [],
        to playlistID: PlaylistID
    ) async throws -> [PlaylistEntry] {
        guard !mediaItems.isEmpty || !refreshedMediaItems.isEmpty else { return [] }
        guard let playlistIndex = playlists.firstIndex(where: { $0.id == playlistID }) else {
            throw PlaylistPersistenceError.playlistNotFound(playlistID)
        }
        var referenceIndex = LocalMediaReferenceIndex(
            references: playlists.lazy.flatMap(\.entries).map(\.media)
        )
        var refreshedReferencesByID: [LocalMediaReferenceID: PersistentLocalMediaReference] = [:]
        func refreshedReference(for media: LocalMedia) throws -> PersistentLocalMediaReference {
            guard let bookmark = media.bookmark else {
                persistenceNotice = .failed(messages.cannotPersistReadOnlyAccess(
                    fileName: media.url.lastPathComponent
                ))
                throw PlaylistPersistenceError.missingBookmark(media.url.path)
            }
            let sharedReference = referenceIndex.reference(matching: media)
            let reference = PersistentLocalMediaReference(
                id: sharedReference?.id ?? media.referenceID,
                bookmark: bookmark,
                lastKnownPath: media.url.path,
                fileIdentity: media.fileIdentity ?? sharedReference?.fileIdentity
            )
            referenceIndex.insert(reference)
            refreshedReferencesByID[reference.id] = reference
            return reference
        }
        for media in refreshedMediaItems {
            _ = try refreshedReference(for: media)
        }
        var entries = try mediaItems.map { media in
            PlaylistEntry(media: try refreshedReference(for: media))
        }
        entries = entries.map { entry in
            PlaylistEntry(
                id: entry.id,
                media: refreshedReferencesByID[entry.media.id] ?? entry.media
            )
        }
        var updatedPlaylists = playlists.map { playlist in
            playlist.replacingEntries(
                playlist.entries.map { entry in
                    guard let reference = refreshedReferencesByID[entry.media.id] else {
                        return entry
                    }
                    return PlaylistEntry(
                        id: entry.id,
                        media: reference,
                        resumePosition: entry.resumePosition,
                        isCompleted: entry.isCompleted,
                        playbackPreferences: entry.playbackPreferences
                    )
                },
                currentEntryID: playlist.currentEntryID
            )
        }
        let playlist = updatedPlaylists[playlistIndex]
        var updatedPlaylist = playlist.replacingEntries(
            playlist.entries + entries,
            currentEntryID: playlist.currentEntryID
        )
        if var round = playlist.randomRound {
            for entry in entries {
                round = round.addingUnplayed(entry.id)
            }
            updatedPlaylist = updatedPlaylist.replacingRandomRound(round)
        }
        updatedPlaylists[playlistIndex] = updatedPlaylist
        try await commit(updatedPlaylists, activePlaylistID: activePlaylistID)
        let refreshedNowPlayingEntries = nowPlayingList.entries.map { nowPlayingEntry in
            guard let reference = refreshedReferencesByID[nowPlayingEntry.media.referenceID]
            else {
                return nowPlayingEntry
            }
            return NowPlayingEntry(
                id: nowPlayingEntry.id,
                media: localMedia(for: reference),
                resumePosition: nowPlayingEntry.resumePosition,
                isCompleted: nowPlayingEntry.isCompleted,
                playbackPreferences: nowPlayingEntry.playbackPreferences
            )
        }
        let appendedNowPlayingEntries = activePlaylistID == playlistID
            ? entries.map {
                    NowPlayingEntry(id: $0.id, media: localMedia(for: $0.media))
                }
            : []
        nowPlayingList = NowPlayingList(
            entries: refreshedNowPlayingEntries + appendedNowPlayingEntries,
            currentIndex: nowPlayingList.currentIndex
        )
        browsingPlaylistID = playlistID
        return entries
    }

    private func localMedia(for reference: PersistentLocalMediaReference) -> LocalMedia {
        LocalMedia(
            url: URL(fileURLWithPath: reference.lastKnownPath),
            referenceID: reference.id,
            bookmark: reference.bookmark,
            fileIdentity: reference.fileIdentity
        )
    }

    private func record(_ error: PlaylistStoreError) {
        switch error {
        case let .nameAlreadyExists(name):
            persistenceNotice = .nameAlreadyExists(name)
        case let .unavailable(message):
            persistenceNotice = .failed(message)
        }
    }

    private func commit(
        _ updatedPlaylists: [Playlist],
        activePlaylistID: PlaylistID?
    ) async throws {
        let library = PlaylistLibrary(
            playlists: updatedPlaylists,
            activePlaylistID: activePlaylistID,
            playerVolume: playerVolume,
            isMuted: isMuted,
            seekStep: seekStep
        )
        do {
            try await playlistStore.commit(library)
            playlists = updatedPlaylists
            persistenceNotice = .none
        } catch let error as PlaylistStoreError {
            record(error)
            throw error
        }
    }

    private func reorderNowPlayingEntries(toMatch entries: [PlaylistEntry]) {
        let currentID = nowPlayingList.currentIndex.flatMap { index in
            nowPlayingList.entries.indices.contains(index) ? nowPlayingList.entries[index].id : nil
        }
        let byID = Dictionary(uniqueKeysWithValues: nowPlayingList.entries.map { ($0.id, $0) })
        let reordered = entries.compactMap { byID[$0.id] }
        nowPlayingList = NowPlayingList(
            entries: reordered,
            currentIndex: currentID.flatMap { id in
                reordered.firstIndex(where: { $0.id == id })
            }
        )
    }
}
