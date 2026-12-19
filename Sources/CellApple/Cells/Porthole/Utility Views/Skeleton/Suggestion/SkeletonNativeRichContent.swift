// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  SkeletonNativeRichContent.swift
//  CellApple
//
//  skeleton-spec/1.3-utkast, avsnitt 14–17, i SwiftUI. Reglene (markdown-tolkning,
//  adresser, framdrift) ligger i CellBase og er testet av samsvarsfixturene. Her tegnes
//  bare det de returnerer.
//

import SwiftUI
import CellBase
#if canImport(AVKit)
import AVKit
#endif

// MARK: - 14 Tekstformat

/// Tegner blokkene fra `SkeletonMarkdown.parse`. HTML tolkes aldri; lenker åpnes som
/// navigasjon ut av flaten (SwiftUI `Text` med `link` bruker miljøets `openURL`).
struct SkeletonMarkdownView: View {
    let blocks: [SkeletonMarkdownBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func attributed(_ runs: [SkeletonInlineRun]) -> AttributedString {
        var result = AttributedString()
        for run in runs {
            var piece = AttributedString(run.text)
            var intent: InlinePresentationIntent = []
            if run.strong { intent.insert(.stronglyEmphasized) }
            if run.emphasis { intent.insert(.emphasized) }
            if run.code { intent.insert(.code) }
            if intent.isEmpty == false { piece.inlinePresentationIntent = intent }
            if let href = run.href, let url = URL(string: href) { piece.link = url }
            result += piece
        }
        return result
    }

    @ViewBuilder
    private func blockView(_ block: SkeletonMarkdownBlock) -> some View {
        switch block {
        case .paragraph(let runs):
            Text(Self.attributed(runs)).fixedSize(horizontal: false, vertical: true)
        case .heading(let level, let runs):
            Text(Self.attributed(runs))
                .font(level == 1 ? .title3 : (level == 2 ? .headline : .subheadline))
                .fontWeight(.bold)
                .accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: false, vertical: true)
        case .bulletList(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").accessibilityHidden(true)
                        Text(Self.attributed(item)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        case .orderedList(let start, let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(start + index).").monospacedDigit()
                        Text(Self.attributed(item)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        case .quote(let runs):
            HStack(alignment: .top, spacing: 8) {
                Rectangle().fill(Color.secondary.opacity(0.4)).frame(width: 3)
                Text(Self.attributed(runs)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        case .code(_, let text):
            ScrollView(.horizontal, showsIndicators: true) {
                Text(text).font(.system(.body, design: .monospaced)).padding(10)
            }
            .background(Color.secondary.opacity(0.1))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        case .table(let header, let rows):
            ScrollView(.horizontal, showsIndicators: true) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow {
                        ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                            Text(Self.attributed(cell)).fontWeight(.semibold)
                        }
                    }
                    Divider()
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(Self.attributed(cell))
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }
}

// MARK: - 15 Video

struct SkeletonNativeVideoView: View {
    let video: SkeletonVideo
    let data: SkeletonRenderDataContext

    private func read(_ keypath: String) -> ValueType? { data.resolve(keypath) }

    private var altText: String? {
        if let keypath = video.altKeypath, case .string(let value)? = data.resolve(keypath) { return value }
        return video.alt
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            stage
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(Color.secondary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            if let title = video.title, title.isEmpty == false {
                Text(title).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var stage: some View {
        switch video.source(read: read) {
        case .ready(let address):
            if let url = URL(string: address) {
                SkeletonNativeVideoPlayer(url: url)
                    .accessibilityLabel(altText ?? video.title ?? "Video")
            } else {
                Text("Videoen kan ikke vises.").foregroundStyle(.red)
            }
        case .notLoaded:
            Text("Video lastes …").font(.footnote).foregroundStyle(.secondary)
        case .invalid:
            Text("Videoen kan ikke vises.").font(.footnote).foregroundStyle(.red)
        }
    }
}

/// 15.3: kontroller alltid, ingen autoavspilling, ingen løkke, lyden slås ikke av.
/// `AVPlayer` starter ikke før brukeren trykker spill.
private struct SkeletonNativeVideoPlayer: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            if let player {
                VideoPlayer(player: player)
            } else {
                Color.clear
            }
        }
        .task(id: url) {
            player?.pause()
            player = AVPlayer(url: url)
        }
        .onDisappear { player?.pause() }
    }
}

// MARK: - 16 Framdrift

struct SkeletonNativeProgressView: View {
    let state: SkeletonProgressState

    var body: some View {
        switch state {
        case .notLoaded:
            Text("Ikke lastet").font(.footnote).foregroundStyle(.secondary)
        case .invalid:
            Text("Framdriften kan ikke vises.").font(.footnote).foregroundStyle(.red)
        case .ready(let report):
            VStack(alignment: .leading, spacing: 6) {
                if let label = report.label { Text(label).fontWeight(.semibold) }
                HStack(spacing: 8) {
                    if let fraction = report.fraction {
                        ProgressView(value: fraction)
                            .accessibilityLabel(report.label ?? "Framdrift")
                            .accessibilityValue("\(report.percent ?? 0) prosent")
                        Text("\(report.percent ?? 0) %").monospacedDigit().font(.footnote)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .accessibilityLabel(report.label ?? "Framdrift")
                            .accessibilityValue("Ubestemt")
                    }
                    Text(SkeletonProgress.statusLabel(report.status))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 1)
                        .overlay(Capsule().stroke(statusColor(report.status)))
                        .foregroundStyle(statusColor(report.status))
                }
                if let statusText = report.statusText {
                    Text(statusText).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if report.steps.isEmpty == false {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(report.steps.enumerated()), id: \.offset) { _, step in
                            HStack(spacing: 8) {
                                Circle()
                                    .strokeBorder(stepColor(step.state), lineWidth: 2)
                                    .background(Circle().fill(step.state == "done" ? stepColor(step.state) : Color.clear))
                                    .frame(width: 10, height: 10)
                                    .accessibilityHidden(true)
                                Text(step.label).font(.footnote)
                                Spacer(minLength: 8)
                                Text(SkeletonProgress.stepStateLabel(step.state)).font(.caption).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "reached": return .green
        case "blocked": return .red
        case "waiting": return .orange
        case "inProgress": return .blue
        default: return .secondary
        }
    }

    private func stepColor(_ state: String) -> Color {
        switch state {
        case "done": return .green
        case "active": return .blue
        case "blocked": return .red
        case "waiting": return .orange
        default: return .secondary
        }
    }
}

// MARK: - 17 ComponentSurface variant

private struct SkeletonCompactHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// `compact`: høyst 240 punkter med lokal «Vis mer» / «Vis mindre». Sender ingenting.
/// `expanded`: hele tilgjengelige bredde. `inline` og `pinned`: uendret.
struct SkeletonComponentVariantFrame<Content: View>: View {
    let variant: SkeletonComponentVariant
    @ViewBuilder let content: () -> Content
    @State private var open = false
    @State private var contentHeight: CGFloat = 0

    private var limit: CGFloat { CGFloat(SkeletonComponentVariant.compactMaximumHeight) }

    var body: some View {
        switch variant {
        case .compact:
            VStack(alignment: .leading, spacing: 4) {
                content()
                    .fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { proxy in
                        Color.clear.preference(key: SkeletonCompactHeightKey.self, value: proxy.size.height)
                    })
                    .frame(maxHeight: open ? nil : limit, alignment: .top)
                    .clipped()
                if contentHeight > limit + 1 {
                    Button(open ? "Vis mindre" : "Vis mer") { open.toggle() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityValue(open ? "Utvidet" : "Kompakt")
                }
            }
            .onPreferenceChange(SkeletonCompactHeightKey.self) { contentHeight = $0 }
        case .expanded:
            content().frame(maxWidth: .infinity, alignment: .leading)
        case .inline, .pinned:
            content()
        }
    }
}
