// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  SkeletonNativeChatBehavior.swift
//  CellBase
//
//  Butler-paritet app ↔ web (HD-0527, 18.12.2026). Rene regler for native
//  renderere, så de kan prøves uten SwiftUI.
//

import Foundation

/// `followTail` på en List: hopp til nyeste rad når en ny rad kommer til slutt.
/// Web gjør det samme i skeleton-runtime.js (`applyFollowTailIntent`).
public enum SkeletonListFollowTail {
    /// Raden native skal rulle til, eller nil når den ikke skal rulle.
    public static func scrollTarget(followTail: Bool?, oldLastID: String?, newLastID: String?) -> String? {
        guard followTail == true, let newLastID, newLastID != oldLastID else { return nil }
        return newLastID
    }
}

/// Et tekstfelt leser cellens verdi tilbake etter en handling, men bare når
/// feltet ikke har ulagret tekst. Da tømmes skrivefeltet når cellen har tømt
/// utkastet etter Send, og det brukeren skriver blir aldri overskrevet.
public enum SkeletonTextAreaReadBack {
    public static func shouldAdopt(remote: String?, local: String, lastPersisted: String?) -> Bool {
        guard let remote, let lastPersisted else { return false }
        return local == lastPersisted && remote != local
    }
}
