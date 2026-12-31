// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

public enum EntityDataExplorerConfiguration {
    public static func make() -> CellConfiguration {
        let endpoint = "cell:///EntityDataExplorer"
        var configuration = CellConfiguration(name: "Entitetsdata", cellReferences: [
            CellReference(endpoint: endpoint, label: "explorer")
        ])
        configuration.discovery = CellConfigurationDiscovery(
            sourceCellEndpoint: endpoint, sourceCellName: "EntityDataExplorerCell",
            purpose: "Les egne entitetsdata ett nivå om gangen, som felt eller JSON.",
            purposeRefs: ["purpose://self-determination.data.exercisability"]
        )
        var columns = SkeletonModifiers()
        columns.layoutVariants = [.init(maxAvailableWidth: 760, axis: .vertical)]
        var search = panel
        search.padding = 10
        var butler = SkeletonButton(keypath: "", label: "Spør Butler",
                                    url: "/porthole?configurationName=Co-Pilot%20Chat")
        butler.modifiers = search
        var body = panel
        body.borderWidth = 0
        body.padding = 20
        configuration.skeleton = .VStack(.init(elements: [
            .HStack(.init(elements: [
                text("Entitetsdata", size: 25, bold: true), .Spacer(.init()), .Button(butler)
            ])),
            text("Les dine egne data fra kilden. Åpne en liste eller et objekt ett nivå om gangen.", color: muted),
            .TextField(.init(sourceKeypath: "explorer.state.search", targetKeypath: "explorer.search",
                             placeholder: "Søk etter keypath eller verdi i innlastede rader", modifiers: search)),
            text(key: "explorer.state.breadcrumb", bold: true),
            text(key: "explorer.state.notice", color: "#92400E"),
            .HStack(.init(elements: [tree, details], spacing: 18, modifiers: columns))
        ], spacing: 12, modifiers: body))
        return configuration
    }

    private static let muted = "#526075"
    private static let blue = "#1D4ED8"

    private static var panel: SkeletonModifiers {
        var style = SkeletonModifiers()
        style.background = "#FFFFFF"
        style.foregroundColor = "#111827"
        style.borderColor = "#DCE1E8"
        style.borderWidth = 1
        style.cornerRadius = 12
        style.padding = 14
        style.flexGrow = 1
        return style
    }

    private static func text(_ label: String = "", key: String? = nil, size: Double = 14,
                             bold: Bool = false, color: String = "#111827") -> SkeletonElement {
        var item = key.map { SkeletonText(keypath: $0) } ?? SkeletonText(text: label)
        var style = SkeletonModifiers()
        style.fontSize = size
        style.fontWeight = bold ? "semibold" : "regular"
        style.foregroundColor = color
        item.modifiers = style
        return .Text(item)
    }

    private static var tree: SkeletonElement {
        let row = SkeletonVStack(elements: [
            .HStack(.init(elements: [
                text(key: "label", bold: true, color: blue), .Spacer(.init()), text(key: "summary", color: muted)
            ], spacing: 8)),
            text(key: "sourceLabel", size: 12, color: muted)
        ], spacing: 3)
        var style = SkeletonModifiers()
        style.itemSpacing = 10
        style.accessibilityLabel = "Entitetsdata"
        style.minHeight = 320
        return .VStack(.init(elements: [
            text("Keypath, verdi og kilde", bold: true),
            .Tree(.init(keypath: "explorer.state.rows", idKeypath: "id", parentIDKeypath: "parentID",
                        levelKeypath: "level", leadingInsetKeypath: "leadingInset",
                        hasChildrenKeypath: "hasChildren", expandedKeypath: "expanded",
                        selectedIDStateKeypath: "explorer.state.selectedID",
                        selectionActionKeypath: "explorer.selectionAction",
                        expansionActionKeypath: "explorer.expansionAction", rowSkeleton: row, modifiers: style))
        ], spacing: 12, modifiers: panel))
    }

    private static var details: SkeletonElement {
        let field = SkeletonVStack(elements: [
            .HStack(.init(elements: [
                text(key: "label", bold: true), .Spacer(.init()), text(key: "summary"),
                text(key: "type", size: 12, color: muted)
            ], spacing: 10))
        ])
        let prefix = "explorer.state.detail."
        let tabs = SkeletonTabs(
            tabsKeypath: "explorer.state.tabs", activeTabStateKeypath: "explorer.state.activeTab",
            selectionActionKeypath: "explorer.selectTab", panels: [
                .init(id: "fields", content: [
                    .List(.init(keypath: prefix + "fields", flowElementSkeleton: field))
                ]),
                .init(id: "json", content: [
                    text("Kildens JSON. Lokale endringer lagres ikke.", size: 12, color: muted),
                    // Source-only. No draft, submit action or write contract.
                    .TextArea(.init(sourceKeypath: prefix + "rawJSON", placeholder: "Ingen JSON å vise",
                                    minLines: 10, maxLines: 28, modifiers: panel))
                ])
            ])
        return .VStack(.init(elements: [
            text(key: prefix + "keypath", size: 16, bold: true, color: blue),
            text(key: prefix + "type", color: muted),
            text(key: prefix + "summary", bold: true),
            text(key: prefix + "sourceLabel"), text(key: prefix + "role", color: muted),
            text(key: prefix + "revisionLabel", color: muted), .Tabs(tabs)
        ], spacing: 10, modifiers: panel))
    }
}
