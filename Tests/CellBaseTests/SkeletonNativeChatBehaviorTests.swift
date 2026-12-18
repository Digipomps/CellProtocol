// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// Butler-paritet app ↔ web (HD-0527, 18.12.2026).
final class SkeletonNativeChatBehaviorTests: XCTestCase {
    func testFollowTailScrollsWhenANewLastRowArrives() {
        XCTAssertEqual(SkeletonListFollowTail.scrollTarget(followTail: true, oldLastID: nil, newLastID: "a:0"), "a:0")
        XCTAssertEqual(SkeletonListFollowTail.scrollTarget(followTail: true, oldLastID: "a:0", newLastID: "b:0"), "b:0")
    }

    func testFollowTailDoesNothingWithoutNewRowOrFlag() {
        XCTAssertNil(SkeletonListFollowTail.scrollTarget(followTail: true, oldLastID: "a:0", newLastID: "a:0"))
        XCTAssertNil(SkeletonListFollowTail.scrollTarget(followTail: true, oldLastID: "a:0", newLastID: nil))
        XCTAssertNil(SkeletonListFollowTail.scrollTarget(followTail: nil, oldLastID: nil, newLastID: "a:0"))
        XCTAssertNil(SkeletonListFollowTail.scrollTarget(followTail: false, oldLastID: nil, newLastID: "a:0"))
    }

    func testReadBackClearsTheComposerAfterTheCellClearedIt() {
        XCTAssertTrue(SkeletonTextAreaReadBack.shouldAdopt(remote: "", local: "hei", lastPersisted: "hei"))
    }

    func testReadBackNeverOverwritesUnsavedTyping() {
        XCTAssertFalse(SkeletonTextAreaReadBack.shouldAdopt(remote: "", local: "heii", lastPersisted: "hei"))
        XCTAssertFalse(SkeletonTextAreaReadBack.shouldAdopt(remote: "", local: "hei", lastPersisted: nil))
        XCTAssertFalse(SkeletonTextAreaReadBack.shouldAdopt(remote: nil, local: "hei", lastPersisted: "hei"))
        XCTAssertFalse(SkeletonTextAreaReadBack.shouldAdopt(remote: "hei", local: "hei", lastPersisted: "hei"))
    }
}
