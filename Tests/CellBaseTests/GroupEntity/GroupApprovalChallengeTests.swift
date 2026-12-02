// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

// What an approval's passkey assertion is bound to (guarantee G6).
//   proposal, decision, approver, nonce   testChallengeBindsProposalDecisionApproverAndNonce
//   fields cannot run into each other     testChallengeFieldsAreLengthPrefixed
//   single use                            testAnAssertionCannotBeReplayed
//   at most 120 seconds                   testAnExpiredNonceIsRefused
//   for this answer only                  testANonceForAnotherProposalDecisionOrApproverIsRefused
//   nothing survives a restart            testNothingSurvivesARestart
//   a new nonce replaces the old          testAskingAgainReplacesTheOutstandingNonce
//   bounded                               testOutstandingNoncesAreBounded
//   one approver cannot fill the book     testOneApproverCannotExhaustTheBook
//   a clock step back keeps nothing alive testAClockStepBackDropsWhatIsNotYetIssued
final class GroupApprovalChallengeTests: XCTestCase {
    private let proposalHash = Data(repeating: 0x11, count: 32)
    private let otherProposalHash = Data(repeating: 0x12, count: 32)
    private let approver = "0B5B0B0E-0000-4000-8000-000000000001"
    private let otherApprover = "0B5B0B0E-0000-4000-8000-000000000002"
    private let nonce = Data(repeating: 0x22, count: 32)
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func refusal(_ body: () throws -> Void) -> GroupApprovalNonceRefusal? {
        do {
            try body()
            return nil
        } catch {
            return error as? GroupApprovalNonceRefusal
        }
    }

    // MARK: The challenge

    func testChallengeBindsProposalDecisionApproverAndNonce() {
        let approve = GroupApprovalChallenge.challenge(
            proposalHash: proposalHash, decision: .approve, approverUUID: approver, nonce: nonce)

        XCTAssertEqual(approve.count, 32)
        XCTAssertEqual(
            approve,
            GroupApprovalChallenge.challenge(proposalHash: proposalHash, decision: .approve, approverUUID: approver, nonce: nonce)
        )
        // An assertion given to reject is not one for approve.
        let reject = GroupApprovalChallenge.challenge(
            proposalHash: proposalHash, decision: .reject, approverUUID: approver, nonce: nonce)
        XCTAssertNotEqual(approve, reject)
        XCTAssertNotEqual(
            approve,
            GroupApprovalChallenge.challenge(proposalHash: otherProposalHash, decision: .approve, approverUUID: approver, nonce: nonce)
        )
        XCTAssertNotEqual(
            approve,
            GroupApprovalChallenge.challenge(proposalHash: proposalHash, decision: .approve, approverUUID: otherApprover, nonce: nonce)
        )
        // And one given for another nonce is not one for this.
        XCTAssertNotEqual(
            approve,
            GroupApprovalChallenge.challenge(
                proposalHash: proposalHash, decision: .approve, approverUUID: approver, nonce: Data(repeating: 0x23, count: 32))
        )
        XCTAssertNotEqual(
            approve,
            GroupApprovalChallenge.challenge(proposalHash: proposalHash, decision: .approve, approverUUID: approver, nonce: Data())
        )
        // SHA-256("haven.group.approval.v2\n" + four fields, each as a
        // four-byte big-endian length and its bytes: 32 × 0x11, "approve" or
        // "reject", the approver's uuid, 32 × 0x22), computed outside this
        // code base, so another runtime can match it.
        XCTAssertEqual(hex(approve), "907062a603145bee084d2154a203569c150bc3106ecf5616020d4eace7692fd1")
        XCTAssertEqual(hex(reject), "319198c9a0a642ecf2975e4e661180a65330ae1a99d26358189f0aeffa4f4711")
        XCTAssertEqual(GroupApprovalChallenge.maximumAge, 120)
        XCTAssertEqual(GroupApprovalChallenge.nonceLength, 32)
        XCTAssertEqual(GroupApprovalChallenge.domainSeparator, "haven.group.approval.v2\n")
    }

    /// Bytes cannot be moved from one field to the next without changing the
    /// challenge.
    func testChallengeFieldsAreLengthPrefixed() {
        let base = GroupApprovalChallenge.challenge(
            proposalHash: Data("abcd".utf8), decision: .approve, approverUUID: "owner-1", nonce: Data("nonce".utf8))
        let shiftedIntoApprover = GroupApprovalChallenge.challenge(
            proposalHash: Data("abcd".utf8), decision: .approve, approverUUID: "owner-1n", nonce: Data("once".utf8))
        let shiftedIntoNonce = GroupApprovalChallenge.challenge(
            proposalHash: Data("abcd".utf8), decision: .approve, approverUUID: "owner-", nonce: Data("1nonce".utf8))
        let shiftedFromHash = GroupApprovalChallenge.challenge(
            proposalHash: Data("abc".utf8), decision: .approve, approverUUID: "owner-1", nonce: Data("nonce".utf8))
        XCTAssertEqual(Set([base, shiftedIntoApprover, shiftedIntoNonce, shiftedFromHash]).count, 4)
    }

    // MARK: The nonce book

    func testIssuedNonceIsFreshAndGivesTheChallenge() throws {
        var book = GroupApprovalNonceBook()
        XCTAssertEqual(book.outstandingCount, 0)
        let issued = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: t0)
        XCTAssertEqual(issued.nonce.count, 32)
        XCTAssertEqual(issued.expiresAt, t0.addingTimeInterval(120))
        XCTAssertEqual(
            issued.challenge,
            GroupApprovalChallenge.challenge(
                proposalHash: proposalHash, decision: .approve, approverUUID: approver, nonce: issued.nonce)
        )
        XCTAssertEqual(book.outstandingCount, 1)

        // Nonces are not derived from what they are for: the same question
        // gets another nonce each time, in this book and in another.
        var other = GroupApprovalNonceBook()
        var seen: Set<Data> = [issued.nonce]
        for _ in 0..<16 {
            XCTAssertTrue(seen.insert(
                try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: t0).nonce).inserted)
            XCTAssertTrue(seen.insert(
                try other.issue(proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: t0).nonce).inserted)
        }
        XCTAssertEqual(book.outstandingCount, 1, "one outstanding nonce per proposal, decision and approver")
    }

    func testAnAssertionCannotBeReplayed() throws {
        var book = GroupApprovalNonceBook()
        let issued = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: t0)

        XCTAssertNoThrow(try book.redeem(
            challenge: issued.challenge, proposalHash: proposalHash, decision: .approve,
            approverUUID: approver, now: t0.addingTimeInterval(5)))
        XCTAssertEqual(book.outstandingCount, 0)

        // The same assertion handed in again, at once and later.
        for delay in [5.0, 6, 60, 119] {
            XCTAssertEqual(refusal {
                try book.redeem(
                    challenge: issued.challenge, proposalHash: proposalHash, decision: .approve,
                    approverUUID: approver, now: t0.addingTimeInterval(delay))
            }, .missing)
        }
        // A new nonce for the same answer does not bring the old one back.
        let next = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: t0.addingTimeInterval(10))
        XCTAssertNotEqual(next.challenge, issued.challenge)
        XCTAssertEqual(refusal {
            try book.redeem(
                challenge: issued.challenge, proposalHash: proposalHash, decision: .approve,
                approverUUID: approver, now: t0.addingTimeInterval(11))
        }, .challengeMismatch)
        XCTAssertEqual(GroupApprovalNonceRefusal.missing.rawValue, "fresh_auth_nonce_missing")
    }

    func testAnExpiredNonceIsRefused() throws {
        var book = GroupApprovalNonceBook()

        // One second before the bound it is accepted.
        var issued = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: t0)
        XCTAssertNoThrow(try book.redeem(
            challenge: issued.challenge, proposalHash: proposalHash, decision: .approve,
            approverUUID: approver, now: t0.addingTimeInterval(119)))

        // At 120 seconds it is not, and not later.
        for age in [120.0, 120.001, 121, 86_400] {
            issued = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: t0)
            XCTAssertEqual(refusal {
                try book.redeem(
                    challenge: issued.challenge, proposalHash: proposalHash, decision: .approve,
                    approverUUID: approver, now: t0.addingTimeInterval(age))
            }, .expired, "age \(age)")
            // An expired nonce is gone: it is not accepted when the clock is
            // set back either.
            XCTAssertEqual(book.outstandingCount, 0)
            XCTAssertEqual(refusal {
                try book.redeem(
                    challenge: issued.challenge, proposalHash: proposalHash, decision: .approve,
                    approverUUID: approver, now: t0.addingTimeInterval(1))
            }, .missing)
        }

        // A nonce presented before it was issued is refused too.
        issued = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: t0)
        XCTAssertEqual(refusal {
            try book.redeem(
                challenge: issued.challenge, proposalHash: proposalHash, decision: .approve,
                approverUUID: approver, now: t0.addingTimeInterval(-1))
        }, .expired)
        XCTAssertEqual(GroupApprovalNonceRefusal.expired.rawValue, "fresh_auth_nonce_expired")
    }

    func testANonceForAnotherProposalDecisionOrApproverIsRefused() throws {
        var book = GroupApprovalNonceBook()
        let issued = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: t0)
        let now = t0.addingTimeInterval(1)

        // Nothing is outstanding for any other answer.
        XCTAssertEqual(refusal {
            try book.redeem(challenge: issued.challenge, proposalHash: otherProposalHash, decision: .approve, approverUUID: approver, now: now)
        }, .missing)
        XCTAssertEqual(refusal {
            try book.redeem(challenge: issued.challenge, proposalHash: proposalHash, decision: .reject, approverUUID: approver, now: now)
        }, .missing)
        XCTAssertEqual(refusal {
            try book.redeem(challenge: issued.challenge, proposalHash: proposalHash, decision: .approve, approverUUID: otherApprover, now: now)
        }, .missing)

        // And when each of them has its own nonce, this one's challenge is
        // not theirs: not even when the nonce itself is placed in a challenge
        // for the other answer.
        let others: [(Data, OrganizationApprovalDecision, String)] = [
            (otherProposalHash, .approve, approver),
            (proposalHash, .reject, approver),
            (proposalHash, .approve, otherApprover),
        ]
        for (hash, decision, who) in others {
            let own = try book.issue(proposalHash: hash, decision: decision, approverUUID: who, now: t0)
            XCTAssertNotEqual(own.nonce, issued.nonce)
            XCTAssertEqual(refusal {
                try book.redeem(challenge: issued.challenge, proposalHash: hash, decision: decision, approverUUID: who, now: now)
            }, .challengeMismatch)
            let transplanted = GroupApprovalChallenge.challenge(
                proposalHash: hash, decision: decision, approverUUID: who, nonce: issued.nonce)
            XCTAssertEqual(refusal {
                try book.redeem(challenge: transplanted, proposalHash: hash, decision: decision, approverUUID: who, now: now)
            }, .challengeMismatch)
            // The bare nonce, or nothing, is not a challenge.
            XCTAssertEqual(refusal {
                try book.redeem(challenge: own.nonce, proposalHash: hash, decision: decision, approverUUID: who, now: now)
            }, .challengeMismatch)
            XCTAssertEqual(refusal {
                try book.redeem(challenge: Data(), proposalHash: hash, decision: decision, approverUUID: who, now: now)
            }, .challengeMismatch)
            // A wrong challenge does not use the right one up.
            XCTAssertNoThrow(try book.redeem(
                challenge: own.challenge, proposalHash: hash, decision: decision, approverUUID: who, now: now))
        }
        // The first nonce is still good for exactly the answer it was issued for.
        XCTAssertEqual(book.outstandingCount, 1)
        XCTAssertNoThrow(try book.redeem(
            challenge: issued.challenge, proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: now))
        XCTAssertEqual(GroupApprovalNonceRefusal.challengeMismatch.rawValue, "fresh_auth_challenge_mismatch")
    }

    func testNothingSurvivesARestart() throws {
        var book = GroupApprovalNonceBook()
        let issued = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: t0)

        // The book cannot be written anywhere: it is neither encodable nor
        // decodable, so a cell that persists its state cannot carry it along.
        XCTAssertFalse((book as Any) is Encodable)
        XCTAssertFalse((GroupApprovalNonceBook.self as Any) is Decodable.Type)
        XCTAssertFalse((issued as Any) is Encodable)

        // After a restart the cell has a new book, and the nonce issued
        // before it is refused although it has not expired and was never used.
        var afterRestart = GroupApprovalNonceBook()
        XCTAssertEqual(afterRestart.outstandingCount, 0)
        XCTAssertEqual(refusal {
            try afterRestart.redeem(
                challenge: issued.challenge, proposalHash: proposalHash, decision: .approve,
                approverUUID: approver, now: t0.addingTimeInterval(1))
        }, .missing)
        // The book that issued it would still have taken it.
        XCTAssertNoThrow(try book.redeem(
            challenge: issued.challenge, proposalHash: proposalHash, decision: .approve,
            approverUUID: approver, now: t0.addingTimeInterval(1)))
    }

    func testAskingAgainReplacesTheOutstandingNonce() throws {
        var book = GroupApprovalNonceBook()
        let first = try book.issue(proposalHash: proposalHash, decision: .reject, approverUUID: approver, now: t0)
        let second = try book.issue(proposalHash: proposalHash, decision: .reject, approverUUID: approver, now: t0.addingTimeInterval(30))
        XCTAssertEqual(book.outstandingCount, 1)
        XCTAssertEqual(second.expiresAt, t0.addingTimeInterval(150))

        XCTAssertEqual(refusal {
            try book.redeem(challenge: first.challenge, proposalHash: proposalHash, decision: .reject, approverUUID: approver, now: t0.addingTimeInterval(31))
        }, .challengeMismatch)
        XCTAssertNoThrow(try book.redeem(
            challenge: second.challenge, proposalHash: proposalHash, decision: .reject, approverUUID: approver, now: t0.addingTimeInterval(149)))
    }

    /// One approver cannot fill the book: asking for more than the bound
    /// drops that approver's own oldest, and nobody else's.
    func testOneApproverCannotExhaustTheBook() throws {
        var book = GroupApprovalNonceBook()
        let bound = GroupApprovalNonceBook.maximumOutstandingPerApprover
        func hash(_ index: Int) -> Data {
            Data([UInt8(index >> 8), UInt8(index & 0xFF)] + [UInt8](repeating: 0x33, count: 30))
        }
        let other = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: otherApprover, now: t0)

        var issued: [GroupApprovalNonce] = []
        for index in 0..<(GroupApprovalNonceBook.maximumOutstanding * 2) {
            issued.append(try book.issue(proposalHash: hash(index), decision: .approve, approverUUID: approver, now: t0))
            XCTAssertLessThanOrEqual(book.outstandingCount, bound + 1)
        }
        XCTAssertEqual(book.outstandingCount, bound + 1)

        // Everybody else still gets a nonce, and the one they held is intact.
        XCTAssertNoThrow(try book.issue(proposalHash: proposalHash, decision: .reject, approverUUID: otherApprover, now: t0.addingTimeInterval(1)))
        XCTAssertNoThrow(try book.redeem(
            challenge: other.challenge, proposalHash: proposalHash, decision: .approve,
            approverUUID: otherApprover, now: t0.addingTimeInterval(2)))

        // The approver's newest are the ones that are left, in order of issue.
        let last = issued.count - 1
        XCTAssertEqual(refusal {
            try book.redeem(challenge: issued[0].challenge, proposalHash: hash(0), decision: .approve, approverUUID: approver, now: t0.addingTimeInterval(2))
        }, .missing)
        XCTAssertEqual(refusal {
            try book.redeem(
                challenge: issued[last - bound].challenge, proposalHash: hash(last - bound), decision: .approve,
                approverUUID: approver, now: t0.addingTimeInterval(2))
        }, .missing)
        for index in (last - bound + 1)...last {
            XCTAssertNoThrow(try book.redeem(
                challenge: issued[index].challenge, proposalHash: hash(index), decision: .approve,
                approverUUID: approver, now: t0.addingTimeInterval(2)), "\(index)")
        }

        // Asking again for an answer that has a nonce drops nothing else.
        var renewing = GroupApprovalNonceBook()
        for index in 0..<bound {
            _ = try renewing.issue(proposalHash: hash(index), decision: .approve, approverUUID: approver, now: t0)
        }
        let renewed = try renewing.issue(proposalHash: hash(0), decision: .approve, approverUUID: approver, now: t0.addingTimeInterval(1))
        XCTAssertEqual(renewing.outstandingCount, bound)
        XCTAssertNoThrow(try renewing.redeem(
            challenge: renewed.challenge, proposalHash: hash(0), decision: .approve, approverUUID: approver, now: t0.addingTimeInterval(2)))
        XCTAssertEqual(
            GroupApprovalNonceBook.maximumOutstanding,
            GroupApprovalNonceBook.maximumOutstandingPerApprover * GroupDefinition.maximumFounders)
    }

    /// A clock that steps back does not keep a nonce alive past its two
    /// minutes: what the clock says is not yet issued is dropped.
    func testAClockStepBackDropsWhatIsNotYetIssued() throws {
        var book = GroupApprovalNonceBook()
        let issued = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: t0)
        XCTAssertEqual(refusal {
            try book.redeem(challenge: issued.challenge, proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: t0.addingTimeInterval(-1))
        }, .expired)
        XCTAssertEqual(book.outstandingCount, 0)

        _ = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: approver, now: t0)
        _ = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: otherApprover, now: t0.addingTimeInterval(-60))
        XCTAssertEqual(book.outstandingCount, 1, "the nonce from the clock's future is gone")
    }

    func testOutstandingNoncesAreBounded() throws {
        var book = GroupApprovalNonceBook()
        for index in 0..<GroupApprovalNonceBook.maximumOutstanding {
            _ = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: "owner-\(index)", now: t0)
        }
        XCTAssertEqual(book.outstandingCount, GroupApprovalNonceBook.maximumOutstanding)
        XCTAssertEqual(refusal {
            _ = try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: "one-more", now: t0.addingTimeInterval(1))
        }, .limit)
        // An answer that already has a nonce can still ask for a new one.
        XCTAssertNoThrow(try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: "owner-0", now: t0.addingTimeInterval(1)))
        XCTAssertEqual(book.outstandingCount, GroupApprovalNonceBook.maximumOutstanding)

        // When the old ones have expired there is room again, and they are gone.
        let later = t0.addingTimeInterval(120)
        XCTAssertNoThrow(try book.issue(proposalHash: proposalHash, decision: .approve, approverUUID: "one-more", now: later))
        XCTAssertEqual(book.outstandingCount, 2, "owner-0 was renewed at one second and lives one second longer")
        XCTAssertEqual(GroupApprovalNonceRefusal.limit.rawValue, "fresh_auth_nonce_limit")
        XCTAssertEqual(GroupApprovalNonceRefusal.allCases.count, 4)
    }
}
