import RhineKit
import SwiftUI
import UIKit

/// Timed LRC scrolls smoothly with distance-faded paper typography; plain text renders as a clean sheet.
@MainActor @Observable
final class LyricsStore {
    static let shared = LyricsStore()
    private(set) var cache: [String: [LyricLine]] = [:]
    private(set) var diagnostics: [String: String] = [:]
    private var loading = Set<String>()

    func lines(for song: Song, client: SubsonicClient?) -> [LyricLine]? {
        if let lines = cache[song.id] { return lines }
        guard let client, !loading.contains(song.id) else { return nil }
        fetch(song: song, client: client)
        return nil
    }

    func reload(song: Song, client: SubsonicClient?) {
        guard let client, !loading.contains(song.id) else { return }
        cache.removeValue(forKey: song.id)
        diagnostics.removeValue(forKey: song.id)
        fetch(song: song, client: client)
    }

    private func fetch(song: Song, client: SubsonicClient) {
        loading.insert(song.id)
        Task {
            let result = await client.lyricLookup(for: song)
            cache[song.id] = result.lines
            if let diag = result.diagnostic {
                diagnostics[song.id] = diag
            }
            loading.remove(song.id)
        }
    }
}

struct LyricsView: View {
    let song: Song
    var compact = false
    @Environment(AppModel.self) private var model
    @Environment(\.palette) private var palette

    var body: some View {
        let lines = LyricsStore.shared.lines(for: song, client: model.client)
        let playing = model.player.current?.id == song.id
        let active = playing ? LyricsParser.activeIndex(lines ?? [], at: model.player.currentTime) : nil
        Group {
            if let lines, !lines.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: compact ? 10 : 16) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                                let isActive = index == active
                                let distance = active.map { abs($0 - index) } ?? 0
                                let fade: Double = {
                                    guard active != nil else { return line.time == nil ? 0.92 : 0.78 }
                                    if isActive { return 1.0 }
                                    switch distance {
                                    case 1: return 0.62
                                    case 2: return 0.42
                                    default: return 0.24
                                    }
                                }()
                                VStack(alignment: .leading, spacing: compact ? 3 : 5) {
                                    Text(line.text)
                                        .font(.mi(compact ? 15 : 19, isActive ? .demibold : .regular))
                                        .lineSpacing(6)
                                        .foregroundStyle(isActive ? palette.accent : (line.time == nil ? palette.ink : palette.muted))
                                    if let secondary = line.secondary, !secondary.isEmpty {
                                        Text(secondary)
                                            .font(.mi(compact ? 12.5 : 14.5, .regular))
                                            .lineSpacing(5)
                                            .foregroundStyle(isActive ? palette.accent.opacity(0.84) : (line.time == nil ? palette.ink.opacity(0.76) : palette.muted.opacity(0.88)))
                                    }
                                }
                                .opacity(fade)
                                .scaleEffect(isActive ? 1.03 : 1.0, anchor: .leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if playing, let t = line.time {
                                        UISelectionFeedbackGenerator().selectionChanged()
                                        model.player.seek(to: t)
                                    }
                                }
                                .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.36), value: active)
                                .id(index)
                            }
                        }
                        .padding(.top, compact ? 28 : 48)
                        .padding(.bottom, compact ? 48 : 96)
                        .padding(.trailing, 8)
                    }
                    .scrollIndicators(.hidden)
                    .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08),
                                                 .init(color: .black, location: 0.88), .init(color: .clear, location: 1)],
                                         startPoint: .top, endPoint: .bottom))
                    .onChange(of: active, initial: true) { _, index in
                        guard let index else { return }
                        withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.52)) { proxy.scrollTo(index, anchor: .center) }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text(lines == nil ? "LOADING LYRICS" : "NO EMBEDDED LYRICS")
                        .font(.mi(8.5)).tracking(1.8).foregroundStyle(palette.muted)
                    Rectangle().fill(palette.line).frame(width: 44, height: 1)
                    Text(lines == nil ? "正在从 Navidrome 读取歌词…" : "《\(song.title)》暂未包含内嵌歌词")
                        .font(.mi(13)).foregroundStyle(palette.muted)
                    if lines != nil, model.client != nil {
                        Button {
                            LyricsStore.shared.reload(song: song, client: model.client)
                        } label: {
                            HStack(spacing: 6) {
                                Text("重新读取歌词").font(.mi(11.5))
                                Text("↻").font(.mi(12))
                            }
                            .foregroundStyle(palette.ink)
                            .padding(.vertical, 7)
                            .overlay(alignment: .bottom) { Rectangle().fill(palette.line).frame(height: 1) }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .padding(.top, 6)

                        if let diag = LyricsStore.shared.diagnostics[song.id], !diag.isEmpty {
                            Text("标签诊断 · \(diag)")
                                .font(.mi(9.5))
                                .lineSpacing(4)
                                .foregroundStyle(palette.muted.opacity(0.76))
                                .textSelection(.enabled)
                                .padding(.top, 8)
                        }
                    }
                }
                .padding(.top, 32)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }
}

/// Caches Subsonic `getAlbumInfo2` metadata (editorial notes, MusicBrainz ID) per album.
@MainActor @Observable
final class AlbumInfoStore {
    static let shared = AlbumInfoStore()
    private(set) var cache: [String: AlbumInfo] = [:]
    private var loading = Set<String>()

    func info(for albumId: String, client: SubsonicClient?) -> AlbumInfo? {
        if let info = cache[albumId] { return info }
        guard let client, !loading.contains(albumId) else { return nil }
        loading.insert(albumId)
        Task {
            let fetched = try? await client.albumInfo(id: albumId)
            cache[albumId] = fetched ?? AlbumInfo()
            loading.remove(albumId)
        }
        return nil
    }
}

/// Third detail tab: Subsonic album notes + Rhine archive specification datasheet + context-aware actions.
struct AlbumAboutView: View {
    let album: Album
    let songs: [Song]
    let focusSong: Song?
    let onOpenFullAlbum: (() -> Void)?
    @Environment(AppModel.self) private var model
    @Environment(\.palette) private var palette
    @State private var feedback: String? = nil
    @State private var feedbackTask: Task<Void, Never>? = nil

    init(
        album: Album,
        songs: [Song],
        focusSong: Song? = nil,
        onOpenFullAlbum: (() -> Void)? = nil
    ) {
        self.album = album
        self.songs = songs
        self.focusSong = focusSong
        self.onOpenFullAlbum = onOpenFullAlbum
    }

    private var isSingleTrackMode: Bool { focusSong != nil }
    private var actionSongs: [Song] { focusSong.map { [$0] } ?? songs }

    var body: some View {
        let info = AlbumInfoStore.shared.info(for: album.id, client: model.client)
        let notes = info?.cleanedNotes

        VStack(alignment: .leading, spacing: 0) {
            if let notes {
                sectionHeader("NOTES / 专辑简介", topPadding: 20)
                Text(notes)
                    .font(.mi(12.5))
                    .lineSpacing(7)
                    .foregroundStyle(palette.ink)
                    .textSelection(.enabled)
                    .padding(.bottom, 18)
                Rectangle().fill(palette.line).frame(height: 1)
            }

            sectionHeader("ARCHIVE SPECIFICATION / 档案规格", topPadding: notes == nil ? 20 : 18)
            specRow(
                left: (isSingleTrackMode ? "TRACK & ALBUM / 所属碟轨" : "VOLUMES & TRACKS / 碟数与曲目", volumesText),
                right: (isSingleTrackMode ? "DURATION / 曲目时长" : "DURATION / 总时长", durationText)
            )
            specRow(
                left: ("FORMAT / 音频编码", formatText),
                right: ("BITRATE / 码率规格", bitrateText)
            )
            specRow(
                left: ("CATALOGUED / 入库记录", createdText),
                right: ("ARCHIVE ID / 档案编号", archiveCode(info))
            )

            if !actionSongs.isEmpty || (isSingleTrackMode && onOpenFullAlbum != nil) {
                HStack(spacing: 8) {
                    Text("ACTIONS / 档案操作")
                        .font(.mi(8)).tracking(1.5).foregroundStyle(palette.muted)
                    if let feedback {
                        HStack(spacing: 5) {
                            Circle().fill(palette.accent).frame(width: 4, height: 4)
                            Text(feedback).font(.mi(10)).foregroundStyle(palette.accent)
                        }
                        .transition(.opacity)
                    }
                }
                .padding(.top, 22)
                .padding(.bottom, 6)

                if isSingleTrackMode, let onOpenFullAlbum {
                    actionRow("查看所属完整专辑", glyph: "↗", action: onOpenFullAlbum)
                }

                if !actionSongs.isEmpty {
                    actionRow(isSingleTrackMode ? "下一首播放此曲" : "下一首播放整张专辑", glyph: "↗") {
                        model.player.playNext(actionSongs)
                        showFeedback("已加入下一首播放")
                    }
                    actionRow(isSingleTrackMode ? "追加此曲至播放队列" : "追加至当前播放队列", glyph: "↗") {
                        model.player.append(actionSongs)
                        showFeedback(isSingleTrackMode ? "已追加至队列" : "已追加 \(actionSongs.count) 首至队列")
                    }
                    if !model.playlists.isEmpty {
                        Menu {
                            ForEach(model.playlists) { list in
                                Button(list.name) {
                                    model.add(actionSongs, to: list)
                                    showFeedback("已加入「\(list.name)」")
                                }
                            }
                        } label: {
                            HStack {
                                Text(isSingleTrackMode ? "将此曲加入歌单" : "整张加入歌单").font(.mi(12)).foregroundStyle(palette.ink)
                                Spacer()
                                Text("+").font(.mi(16)).foregroundStyle(palette.muted)
                            }
                            .padding(.vertical, 10)
                            .frame(minHeight: 44)
                            .overlay(alignment: .bottom) { Rectangle().fill(palette.line).frame(height: 1) }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 32)
        .onDisappear { feedbackTask?.cancel() }
    }

    private var volumesText: String {
        if let focusSong {
            let total = songs.isEmpty ? (album.songCount ?? 1) : songs.count
            let discs = max(1, Set(songs.compactMap(\.discNumber)).count)
            let trk = focusSong.track ?? songs.firstIndex(where: { $0.id == focusSong.id }).map { $0 + 1 }
            if total <= 1 { return "单曲发行 · 1 首" }
            if discs > 1 || (focusSong.discNumber ?? 1) > 1 {
                return "DISC \(focusSong.discNumber ?? 1) · 第 \(trk.map(String.init) ?? "-") / \(total) 首"
            }
            if let trk { return "第 \(trk) 首 / 专辑共 \(total) 首" }
            return "专辑共 \(total) 首"
        }
        let discs = max(1, Set(songs.compactMap(\.discNumber)).count)
        let count = songs.isEmpty ? (album.songCount ?? 0) : songs.count
        return discs > 1 ? "\(discs) DISCS · \(count) 首" : "1 DISC · \(count) 首"
    }

    private var durationText: String {
        if let focusSong {
            let d = focusSong.duration ?? 0
            return d > 0 ? clockText(d) : "未提供"
        }
        let total = songs.isEmpty ? (album.duration ?? 0) : songs.reduce(0) { $0 + ($1.duration ?? 0) }
        return total > 0 ? clockText(total) : "未提供"
    }

    private var formatText: String {
        let formats = Array(Set(actionSongs.compactMap { $0.suffix?.uppercased() })).sorted()
        return formats.isEmpty ? "NAVIDROME STREAM" : formats.joined(separator: " / ")
    }

    private var bitrateText: String {
        let rates = actionSongs.compactMap(\.bitRate).filter { $0 > 0 }
        guard let lo = rates.min(), let hi = rates.max() else { return "原盘流 / 未标注" }
        return lo == hi ? "\(lo) kbps" : "\(lo)–\(hi) kbps"
    }

    private var createdText: String {
        if let created = album.created, created.count >= 10 {
            return String(created.prefix(10))
        }
        return "Navidrome 音乐库"
    }

    private func archiveCode(_ info: AlbumInfo?) -> String {
        if let mbid = info?.musicBrainzId, !mbid.isEmpty {
            return "MB-\(mbid.prefix(8).uppercased())"
        }
        return "ND-\(album.id.prefix(8).uppercased())"
    }

    private func sectionHeader(_ text: String, topPadding: CGFloat) -> some View {
        Text(text)
            .font(.mi(8))
            .tracking(1.5)
            .foregroundStyle(palette.muted)
            .padding(.top, topPadding)
            .padding(.bottom, 10)
    }

    private func specRow(left: (String, String), right: (String, String)) -> some View {
        HStack(alignment: .top, spacing: 18) {
            specCell(label: left.0, value: left.1)
            specCell(label: right.0, value: right.1)
        }
        .padding(.vertical, 11)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.line).frame(height: 1) }
    }

    private func specCell(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.mi(7)).tracking(0.6).foregroundStyle(palette.muted).lineLimit(1)
            Text(value).font(.mi(11.5)).monospacedDigit().foregroundStyle(palette.ink).lineLimit(1).truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func actionRow(_ title: String, glyph: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).font(.mi(12)).foregroundStyle(palette.ink)
                Spacer()
                Text(glyph).font(.mi(16)).foregroundStyle(palette.muted)
            }
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .overlay(alignment: .bottom) { Rectangle().fill(palette.line).frame(height: 1) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    private func showFeedback(_ message: String) {
        feedbackTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) { feedback = message }
        feedbackTask = Task {
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.25)) { feedback = nil }
        }
    }
}
