// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import SwiftUI
import CellBase

// Fixed value axis (spec.yMin / spec.yMax), skeleton-spec/1.1-utkast.
// The axis, clipping and baseline come from `SkeletonChartAxis` in CellBase.
// Raw values are kept for labels and action payloads; only drawing is clipped.

func visualizationAxisValueText(_ value: Double) -> String {
    if value.rounded() == value, abs(value) < 1e15 {
        return String(format: "%.0f", value)
    }
    return String(format: "%.2f", value)
        .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
        .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
}

func visualizationClipAccessibilityText(_ placement: SkeletonChartAxisPlacement) -> String {
    let value = visualizationAxisValueText(placement.rawValue)
    switch placement.clip {
    case .above: return "\(value), over aksen"
    case .below: return "\(value), under aksen"
    case .inside: return value
    }
}

/// Tick labels on the leading edge (KAN in 1.1): yMin, 0 when inside, yMax.
private struct VisualizationAxisTicks: View {
    let axis: SkeletonChartAxis
    let plotHeight: CGFloat

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ForEach(Array(axis.recommendedTicks.enumerated()), id: \.offset) { _, tick in
                let position = axis.place(tick)?.position ?? 0
                Text(visualizationAxisValueText(tick))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .position(x: 18, y: plotHeight * (1 - position))
            }
        }
        .frame(width: 36, height: plotHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Akse fra \(visualizationAxisValueText(axis.yMin ?? 0)) til \(visualizationAxisValueText(axis.yMax ?? 0))")
    }
}

private struct VisualizationAxisGridLines: View {
    let axis: SkeletonChartAxis
    let plotHeight: CGFloat

    var body: some View {
        GeometryReader { geometry in
            ForEach(Array(axis.recommendedTicks.enumerated()), id: \.offset) { _, tick in
                let y = plotHeight * (1 - (axis.place(tick)?.position ?? 0))
                Path { path in
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: geometry.size.width, y: y))
                }
                .stroke(Color.secondary.opacity(tick == 0 ? 0.6 : 0.25), lineWidth: tick == 0 ? 1 : 0.5)
            }
        }
        .frame(height: plotHeight)
    }
}

private struct VisualizationClipMarker: View {
    let clip: SkeletonChartAxisClip

    var body: some View {
        switch clip {
        case .above:
            Image(systemName: "arrowtriangle.up.fill").font(.caption2).foregroundColor(.orange)
        case .below:
            Image(systemName: "arrowtriangle.down.fill").font(.caption2).foregroundColor(.orange)
        case .inside:
            EmptyView()
        }
    }
}

struct VisualizationFixedAxisBarChart: View {
    let axis: SkeletonChartAxis
    let points: [VisualizationChartPoint]
    let selection: VisualizationSelectionState
    let activatePoint: ((ValueType, Int, String?, String?) -> Void)?

    var body: some View {
        GeometryReader { geometry in
            let plotHeight = max(geometry.size.height - 36, 1)
            let basePosition = axis.baselinePosition ?? 0
            HStack(alignment: .top, spacing: 6) {
                VisualizationAxisTicks(axis: axis, plotHeight: plotHeight)
                ZStack(alignment: .topLeading) {
                    VisualizationAxisGridLines(axis: axis, plotHeight: plotHeight)
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                            let isSelected = selection.contains(id: point.id, index: index)
                            VStack(spacing: 8) {
                                ZStack(alignment: .top) {
                                    if point.suppressed {
                                        // Unchanged meaning: no number, a dashed mark at the baseline.
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .stroke(Color.secondary.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                            .frame(height: 24)
                                            .offset(y: plotHeight * (1 - basePosition) - 24)
                                        Text(point.suppressedLabel)
                                            .font(.caption2.italic())
                                            .foregroundColor(.red)
                                            .offset(y: plotHeight * (1 - basePosition) - 40)
                                    } else if let placement = axis.place(point.value),
                                              let extent = axis.barExtent(point.value) {
                                        // Minimum height (SKAL): 2 % of plot height from CellBase,
                                        // and at least one visible point for any non-baseline value.
                                        // A value on the baseline gets a separate zero mark.
                                        let isZero = extent.top == extent.bottom
                                        let rawHeight = plotHeight * (extent.top - extent.bottom)
                                        let height = isZero ? 0 : max(rawHeight, 1)
                                        // Upward bars end above the baseline; downward bars start at it.
                                        let topPosition = extent.top > basePosition
                                            ? min(basePosition + Double(height / plotHeight), 1)
                                            : basePosition
                                        Rectangle()
                                            .fill(point.color ?? (isSelected ? Color.accentColor : Color.accentColor.opacity(0.72)))
                                            .frame(height: height)
                                            .offset(y: plotHeight * (1 - topPosition))
                                        if isZero {
                                            Rectangle()
                                                .fill(Color.primary.opacity(0.7))
                                                .frame(height: 2)
                                                .offset(y: plotHeight * (1 - basePosition) - 1)
                                        }
                                        if placement.clip == .above {
                                            VisualizationClipMarker(clip: .above).offset(y: -2)
                                        } else if placement.clip == .below {
                                            VisualizationClipMarker(clip: .below).offset(y: plotHeight - 10)
                                        }
                                    }
                                }
                                .frame(height: plotHeight, alignment: .top)
                                .clipped()
                                Text(point.label)
                                    .font(.caption2)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 2)
                            .contentShape(Rectangle())
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(accessibilityText(point))
                            .onTapGesture {
                                activatePoint?(point.raw, index, point.id, point.label)
                            }
                        }
                    }
                }
            }
            .overlay(alignment: .bottomLeading) {
                if axis.isTruncated {
                    Text("Avkortet akse")
                        .font(.caption2.italic())
                        .foregroundStyle(.secondary)
                        .offset(y: 14)
                }
            }
        }
        .frame(height: 220)
    }

    private func accessibilityText(_ point: VisualizationChartPoint) -> String {
        if point.suppressed { return "\(point.label) \(point.suppressedLabel)" }
        guard let placement = axis.place(point.value) else { return point.label }
        return "\(point.label) \(visualizationClipAccessibilityText(placement))"
    }
}

struct VisualizationFixedAxisLineChart: View {
    let axis: SkeletonChartAxis
    let points: [VisualizationChartPoint]
    let selection: VisualizationSelectionState
    let activatePoint: ((ValueType, Int, String?, String?) -> Void)?

    var body: some View {
        GeometryReader { geometry in
            let plotHeight = max(geometry.size.height - 36, 1)
            HStack(alignment: .top, spacing: 6) {
                VisualizationAxisTicks(axis: axis, plotHeight: plotHeight)
                GeometryReader { plot in
                    let positions = self.positions(width: plot.size.width, plotHeight: plotHeight)
                    let clips = points.map { $0.suppressed ? SkeletonChartAxisClip.inside : (axis.place($0.value)?.clip ?? .inside) }
                    ZStack {
                        VisualizationAxisGridLines(axis: axis, plotHeight: plotHeight)
                        // Segments between two unclipped points: solid. A segment that
                        // touches a clipped point is dashed (not a measured plateau).
                        // A suppressed bucket still breaks the line.
                        Path { path in
                            for (a, b) in pairs(where: { clips[$0] == .inside && clips[$1] == .inside }) {
                                path.move(to: positions[a]); path.addLine(to: positions[b])
                            }
                        }
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
                        Path { path in
                            for (a, b) in pairs(where: { clips[$0] != .inside || clips[$1] != .inside }) {
                                path.move(to: positions[a]); path.addLine(to: positions[b])
                            }
                        }
                        .stroke(Color.accentColor.opacity(0.7), style: StrokeStyle(lineWidth: 2, dash: [4, 4]))

                        ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                            let location = positions[index]
                            let isSelected = selection.contains(id: point.id, index: index)
                            if point.suppressed {
                                Circle()
                                    .fill(Color.white)
                                    .frame(width: 10, height: 10)
                                    .overlay(Circle().stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, dash: [2, 2])))
                                    .position(location)
                                    .accessibilityLabel("\(point.label) \(point.suppressedLabel)")
                            } else if let placement = axis.place(point.value) {
                                Group {
                                    if placement.clip == .inside {
                                        Circle()
                                            .fill(point.color ?? (isSelected ? Color.accentColor : Color.white))
                                            .frame(width: isSelected ? 14 : 10, height: isSelected ? 14 : 10)
                                            .overlay(Circle().stroke(Color.accentColor, lineWidth: 2))
                                    } else {
                                        VisualizationClipMarker(clip: placement.clip)
                                    }
                                }
                                .position(location)
                                .contentShape(Rectangle())
                                .accessibilityLabel("\(point.label) \(visualizationClipAccessibilityText(placement))")
                                .onTapGesture {
                                    activatePoint?(point.raw, index, point.id, point.label)
                                }
                            }
                            Text(point.label)
                                .font(.caption2)
                                .position(x: location.x, y: plotHeight + 14)
                        }
                    }
                }
            }
        }
        .frame(height: 220)
    }

    private func positions(width: CGFloat, plotHeight: CGFloat) -> [CGPoint] {
        let base = axis.baselinePosition ?? 0
        let stepX = points.count > 1 ? max(width - 16, 1) / CGFloat(points.count - 1) : 0
        return points.enumerated().map { index, point in
            let x = points.count > 1 ? 8 + CGFloat(index) * stepX : width / 2
            let position = point.suppressed ? base : (axis.place(point.value)?.position ?? base)
            return CGPoint(x: x, y: plotHeight * (1 - position))
        }
    }

    /// Adjacent index pairs with no suppressed bucket between them.
    private func pairs(where include: (Int, Int) -> Bool) -> [(Int, Int)] {
        guard points.count > 1 else { return [] }
        return (0..<(points.count - 1)).compactMap { i in
            guard !points[i].suppressed, !points[i + 1].suppressed, include(i, i + 1) else { return nil }
            return (i, i + 1)
        }
    }
}
