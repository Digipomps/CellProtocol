// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import SwiftUI
import CellBase

/// Lets a host editor (Binding's Edit mode) select every element the ordinary renderer draws,
/// instead of keeping a second, partial renderer for edit mode (HD-0688).
///
/// The host installs a decorator with `.skeletonEditorDecorator(_:)`. `SkeletonView` then hands
/// every element it renders to the decorator together with the element's structural path, so
/// the host can draw a selection frame, catch taps and anchor its toolbar.
///
/// Paths follow the same child convention as the web editor (CellScaffold
/// `PortholeWebEditorSupport` `child(at:)`, `skeleton-runtime.js` `data-skeleton-path`):
/// - stacks, ScrollView, ZStack and static Grid: index in `elements`
/// - Section: index in `content` (header and footer are not addressable, as on web)
/// - Tabs: running index through all panels' content (`offset + index`)
/// - List: child `0` is `flowElementSkeleton`; every data row renders that template at
///   `<listPath>.0`, so selecting inside any row selects the template element
/// Rows from Reference flows, dynamic Grid items, Tree and ComponentSurface get no path
/// (`nil`), which matches the web editor; the decorator is not called for them.
public struct SkeletonEditorDecorator {
    public let decorate: (_ path: [Int], _ element: SkeletonElement, _ content: AnyView) -> AnyView

    public init(decorate: @escaping (_ path: [Int], _ element: SkeletonElement, _ content: AnyView) -> AnyView) {
        self.decorate = decorate
    }
}

public enum SkeletonEditorPaths {
    /// Index of `flowElementSkeleton` inside a List, as on web.
    public static let listTemplateIndex = 0
}

private struct SkeletonEditorDecoratorKey: EnvironmentKey {
    static let defaultValue: SkeletonEditorDecorator? = nil
}

private struct SkeletonEditorPathKey: EnvironmentKey {
    static let defaultValue: [Int]? = []
}

public extension EnvironmentValues {
    /// Installed by an editing host. `nil` (the default) means ordinary rendering.
    var skeletonEditorDecorator: SkeletonEditorDecorator? {
        get { self[SkeletonEditorDecoratorKey.self] } set { self[SkeletonEditorDecoratorKey.self] = newValue }
    }

    /// Structural path of the element about to render; `nil` when it cannot be addressed.
    var skeletonEditorPath: [Int]? {
        get { self[SkeletonEditorPathKey.self] } set { self[SkeletonEditorPathKey.self] = newValue }
    }
}

public extension View {
    /// Turns on edit-mode decoration for every `SkeletonView` below, starting at the root path.
    func skeletonEditorDecorator(_ decorator: SkeletonEditorDecorator?) -> some View {
        environment(\.skeletonEditorDecorator, decorator)
            .environment(\.skeletonEditorPath, [])
    }
}

extension Optional where Wrapped == [Int] {
    /// The child path, or `nil` when the parent itself has no path.
    func skeletonEditorChild(_ index: Int) -> [Int]? {
        map { $0 + [index] }
    }
}
