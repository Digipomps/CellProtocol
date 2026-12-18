// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  SkeletonEnclosingScroll.swift
//  CellApple
//
//  En vertikal Skeleton ScrollView gir innholdet sitt en ScrollViewProxy, så en
//  List med `followTail` inne i den kan rulle den ytre visningen til nyeste rad
//  i stedet for å legge en ny ScrollView uten egen høyde inni.
//

import SwiftUI

private struct SkeletonEnclosingVerticalScrollProxyKey: EnvironmentKey {
    static let defaultValue: ScrollViewProxy? = nil
}

extension EnvironmentValues {
    var skeletonEnclosingVerticalScrollProxy: ScrollViewProxy? {
        get { self[SkeletonEnclosingVerticalScrollProxyKey.self] }
        set { self[SkeletonEnclosingVerticalScrollProxyKey.self] = newValue }
    }
}
