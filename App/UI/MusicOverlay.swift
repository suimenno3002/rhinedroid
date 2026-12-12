import RhineKit
import SwiftUI

/// The 2D layer above the shelf (music-app.ts stage children).
struct MusicOverlay: View {
    let portrait: Bool
    let size: CGSize
    @Environment(AppModel.self) private var model
    @Environment(\.palette) private var palette

    var body: some View {
        let browsing = model.mode == .archive && !model.overview
        let drawerAllowed = browsing && model.panel == nil
        ZStack {
            Group {
                // .music-browse-veil (music.css:561-569, 2483-2490).
                LinearGradient(stops: portrait ? [
                    .init(color: .clear, location: 0.40), .init(color: palette.veil, location: 0.62),
                    .init(color: palette.pageBackground, location: 0.86),
                ] : [
                    .init(color: .clear, location: 0.42), .init(color: palette.veil, location: 0.66),
                    .init(color: palette.pageBackground, location: 0.96),
                ], startPoint: portrait ? .top : .leading, endPoint: portrait ? .bottom : .trailing)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                AlbumCallout(portrait: portrait, size: size)
                ShelfNavigation(portrait: portrait)
            }
            .opacity(browsing ? 1 : 0)
            .allowsHitTesting(browsing)
            .animation(browsing ? .timingCurve(0.45, 0, 0.25, 1, duration: 0.72) : .timingCurve(0.4, 0, 1, 1, duration: 0.14), value: browsing)

            if model.mode == .detail {
                DetailView(portrait: portrait, size: size)
                    .transition(.opacity.animation(.timingCurve(0.45, 0, 0.25, 1, duration: 0.72)))
            }
            if model.overview { OverviewLayer(portrait: portrait, size: size) }

            BottomLine(portrait: portrait)

            // Arrangements live in a drawer: swipe in from the left edge to show, tap outside or swipe back to hide.
            if drawerAllowed && model.arrangementsOpen {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture { model.setArrangements(false) }
                    .gesture(DragGesture(minimumDistance: 20).onEnded { if $0.translation.width < -40 { model.setArrangements(false) } })
                LinearGradient(stops: [
                    .init(color: palette.pageBackground.opacity(0.96), location: 0),
                    .init(color: palette.pageBackground.opacity(0.86), location: 0.6),
                    .init(color: palette.pageBackground.opacity(0), location: 1),
                ], startPoint: .leading, endPoint: .trailing)
                .frame(width: 320)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .transition(.opacity)
            }
            if drawerAllowed && !model.arrangementsOpen {
                Color.clear
                    .frame(width: 22)
                    .contentShape(Rectangle())
                    .onTapGesture { model.setArrangements(true) }
                    .gesture(DragGesture(minimumDistance: 10).onEnded { if $0.translation.width > 40 { model.setArrangements(true) } })
                    .overlay(alignment: .leading) {
                        // Faint handle hinting at the drawer.
                        Capsule().fill(palette.ink.opacity(0.18)).frame(width: 2, height: 36).padding(.leading, 4)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .ignoresSafeArea()
            }

            TopBar(portrait: portrait)

            // Above the top bar so nothing in it can intercept the tap.
            if model.mode == .detail {
                Button { model.back() } label: {
                    Text("← 返回专辑架").font(.mi(11)).foregroundStyle(palette.ink)
                        .padding(.trailing, 40).frame(minHeight: 48).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.leading, portrait ? 16 : 20).padding(.top, portrait ? 128 : 74)
            }
            PanelHost()
        }
        .animation(.default, value: model.panel)
        .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.3), value: model.arrangementsOpen)
    }
}

/// `.music-overview` chrome over the zoomed-out shelf: heading, projected 3D column placards,
/// return button and column stepper (ui-spec.md §8).
struct OverviewLayer: View {
    let portrait: Bool
    let size: CGSize
    @Environment(AppModel.self) private var model
    @Environment(\.palette) private var palette
    @State private var expandedLane: Int?

    var body: some View {
        let layout = model.layout
        let labelWidth: CGFloat = size.width < 600 ? 116 : 160

        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
            let _ = context.date
            let progress = model.shelf?.scene.overviewProgress ?? 1
            let labelsReady = progress > 0.72
            let labels = labelsReady
                ? culledLabels(model.shelf?.scene.columnLabels() ?? [], expanded: expandedLane, selected: model.selectedLane)
                : []

            ZStack {
                // Projected 3D column placards
                ZStack {
                    ForEach(labels, id: \.lane) { item in
                        placard(item, labelWidth: labelWidth)
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .offset(y: 10)).animation(.timingCurve(0.4, 0, 0.2, 1, duration: 0.42)),
                                removal: .opacity.combined(with: .offset(y: 6)).animation(.timingCurve(0.4, 0, 1, 1, duration: 0.22))
                            ))
                    }
                }
                .animation(.timingCurve(0.4, 0, 0.2, 1, duration: 0.36), value: labelsReady)

                VStack(alignment: .leading, spacing: 7) {
                    Text("COLLECTION / OVERVIEW").font(.mi(9)).tracking(2.07).foregroundStyle(palette.muted)
                    Text(model.sortMode == .playlists ? "歌单 · \(model.arrangementName)" : "\(model.sortMode.name)浏览收藏")
                        .font(.mi(19)).tracking(2.28)
                    if let currentName = layout.columnNames[safe: model.selectedLane] {
                        Text("\(currentName)  ·  \(String(format: "%02d", model.selectedLane + 1)) / \(String(format: "%02d", layout.columns.count))")
                            .font(.mi(11)).monospacedDigit().foregroundStyle(palette.accent)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.leading, portrait ? 16 : 20).padding(.top, portrait ? 134 : 76)
                .allowsHitTesting(false)

                Button { model.toggleOverview() } label: {
                    HStack(spacing: 11) { IconView(icon: .chevronLeft, size: 16); Text("返回近景").font(.mi(12)).tracking(0.72) }
                        .padding(.vertical, 9)
                        .frame(minHeight: 48)
                        .overlay(alignment: .bottom) { Rectangle().fill(palette.line).frame(height: 1) }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .padding(.leading, 20).padding(.bottom, 30)

                HStack(spacing: 10) {
                    overviewStepButton("←") { model.stepLane(-1, inOverview: true) }
                    overviewStepButton("→") { model.stepLane(1, inOverview: true) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 20).padding(.bottom, 30)
            }
        }
        .foregroundStyle(palette.ink)
        .onChange(of: model.selectedLane) { _, _ in
            if expandedLane != nil {
                withAnimation(.timingCurve(0.4, 0, 0.2, 1, duration: 0.24)) { expandedLane = nil }
            }
        }
        .transition(.opacity.animation(.timingCurve(0.4, 0, 0.2, 1, duration: 0.42)))
    }

    private func overviewStepButton(_ glyph: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(glyph)
                .font(.mi(18))
                .frame(width: 48, height: 48)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.line, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    private func placard(_ label: ArchiveScene.ColumnLabel, labelWidth: CGFloat) -> some View {
        let isSelected = label.lane == model.selectedLane
        let isExpanded = expandedLane == label.lane
        let enterWidth: CGFloat = 76
        let cardHeight: CGFloat = 50
        let stemHeight: CGFloat = 22
        let cx = CGFloat(label.x) * size.width
        let cy = CGFloat(label.y) * size.height
        let unitText = model.sortMode.usesGroups ? "首曲目" : "张专辑"
        let title = model.layout.columnNames[safe: label.lane] ?? ""
        let caption = "\(String(format: "%02d", label.lane + 1)) / \(label.count) \(unitText)"

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    withAnimation(.timingCurve(0.4, 0, 0.2, 1, duration: 0.38)) {
                        expandedLane = isExpanded ? nil : label.lane
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(title).font(.mi(12)).foregroundStyle(palette.ink).lineLimit(1)
                        Text(caption).font(.mi(9)).tracking(0.54).monospacedDigit().foregroundStyle(palette.muted).lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 9)
                    .frame(width: labelWidth, height: cardHeight, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)

                if isExpanded {
                    Button {
                        enterColumn(label.lane)
                    } label: {
                        Text("进入 →")
                            .font(.mi(11))
                            .foregroundStyle(palette.accent)
                            .frame(width: enterWidth, height: cardHeight)
                            .overlay(alignment: .leading) { Rectangle().fill(palette.line).frame(width: 1) }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .transition(.opacity.combined(with: .offset(x: -6)))
                }
            }
            .background {
                ZStack {
                    Rectangle().fill(.ultraThinMaterial)
                    Rectangle().fill(palette.surface.opacity(0.87))
                }
            }
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(isSelected ? palette.accent : palette.line)
                    .frame(height: isSelected ? 2 : 1)
            }
            .shadow(color: .black.opacity(0.06 + 0.16 * palette.night), radius: 12, y: 6)

            Rectangle()
                .fill(palette.line)
                .frame(width: 1, height: stemHeight)
                .padding(.leading, labelWidth / 2)
                .allowsHitTesting(false)
        }
        .frame(width: isExpanded ? labelWidth + enterWidth : labelWidth, height: cardHeight + stemHeight, alignment: .topLeading)
        .position(x: cx + (isExpanded ? enterWidth / 2 : 0), y: cy - cardHeight / 2 + stemHeight / 2)
    }

    private func enterColumn(_ lane: Int) {
        let column = model.layout.columns[safe: lane] ?? []
        let currentRow = model.layout.row(of: model.selectedId) ?? 0
        let key = column[safe: min(currentRow, max(0, column.count - 1))] ?? model.selectedId
        expandedLane = nil
        model.enterFromOverview(key)
    }

    /// Deduplicates wrapped short-library columns, orders by priority (expanded > selected > centre)
    /// and rejects off-screen or overlapping placards (ui-spec.md §8.5).
    private func culledLabels(_ raw: [ArchiveScene.ColumnLabel], expanded: Int?, selected: Int) -> [ArchiveScene.ColumnLabel] {
        guard size.width > 0, size.height > 0 else { return [] }
        var bestByLane: [Int: ArchiveScene.ColumnLabel] = [:]
        for item in raw {
            if let prev = bestByLane[item.lane] {
                if abs(item.x - 0.5) < abs(prev.x - 0.5) { bestByLane[item.lane] = item }
            } else {
                bestByLane[item.lane] = item
            }
        }
        let candidates = bestByLane.values.sorted { a, b in
            let rankA = a.lane == expanded ? 0 : (a.lane == selected ? 1 : 2)
            let rankB = b.lane == expanded ? 0 : (b.lane == selected ? 1 : 2)
            if rankA != rankB { return rankA < rankB }
            return abs(a.x - 0.5) < abs(b.x - 0.5)
        }
        let labelW: CGFloat = size.width < 600 ? 116 : 160
        let enterW: CGFloat = 76
        var placed: [(minX: CGFloat, maxX: CGFloat, y: CGFloat, item: ArchiveScene.ColumnLabel)] = []
        for item in candidates {
            let cx = CGFloat(item.x) * size.width
            let cy = CGFloat(item.y) * size.height
            let extra: CGFloat = item.lane == expanded ? enterW : 0
            let left = cx - labelW / 2
            let right = cx + labelW / 2 + extra
            guard left >= 14, right <= size.width - 14, cy >= 115, cy <= size.height - 96 else { continue }
            let overlaps = placed.contains { p in
                abs(cy - p.y) < 62 && left < p.maxX + 10 && right > p.minX - 10
            }
            if !overlaps { placed.append((left, right, cy, item)) }
        }
        return placed.map(\.item).sorted { $0.lane < $1.lane }
    }
}
