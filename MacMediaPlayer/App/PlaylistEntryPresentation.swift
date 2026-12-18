import SwiftUI

/// 当前播放项、浏览选择和保存的续播条目各自独立。仅当前媒体拥有播放状态。
struct PlaylistEntryPresentation {
    let selected: Bool
    let symbol: String
    let color: Color
    let accessibilityValue: String
    private let currentLabel: String?
    private let status: String

    var current: Bool { currentLabel != nil }

    init(
        state: PlaybackState?, selected: Bool, missing: Bool, resumePosition: TimeInterval?,
        isCompleted: Bool = false, bookmarked: Bool = false, unavailable: Bool = false, localization: AppLocalization
    ) {
        self.selected = selected
        currentLabel = state == nil ? nil : localization.text("当前")
        if missing {
            symbol = "exclamationmark.triangle.fill"
            color = .orange
            status = localization.text("playlist.fileMissing")
        } else if let state {
            (symbol, color, status) = Self.appearance(for: state, localization: localization)
        } else if unavailable {
            symbol = "xmark.octagon.fill"
            color = .red
            status = localization.text("playlist.unavailable")
        } else {
            symbol = bookmarked ? "bookmark.fill" : "play.rectangle"
            color = .secondary
            if let saved = PlaylistEntry.validResumePosition(resumePosition, isCompleted: isCompleted) {
                status = localization.format("ui.savedPosition", localization.mediaDuration(saved))
            } else {
                status = ""
            }
        }

        var descriptions: [String] = []
        if selected { descriptions.append(localization.text("playlist.selected")) }
        if state != nil {
            descriptions.append(localization.text("playlist.currentPlayback"))
        } else if bookmarked {
            descriptions.append(localization.text("playlist.currentItem"))
        }
        if !status.isEmpty { descriptions.append(status) }
        accessibilityValue = localization.list(descriptions)
    }

    func detail(fileExtension: String, index: Int) -> String {
        let format = fileExtension.uppercased()
        let parts = if let currentLabel {
            [currentLabel, status, format]
        } else {
            [String(format: "%02d", index + 1), format, status]
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private static func appearance(
        for state: PlaybackState, localization: AppLocalization
    ) -> (String, Color, String) {
        let symbol: String
        switch state {
        case .playing: symbol = "waveform"
        case .paused: symbol = "pause.fill"
        case .loading: symbol = "hourglass"
        case .stopped: symbol = "stop.fill"
        case .idle: symbol = "play.fill"
        case .failed: return ("xmark.octagon.fill", .red, localization.text("playlist.unavailable"))
        }
        return (symbol, .accentColor, PlaybackStatusText.status(for: state, localization: localization))
    }
}
