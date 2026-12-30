// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
import CellBase
@testable import CellSurfaceEditing

final class SurfaceJournalTests: XCTestCase {
    private let owner = SurfaceActor(identityUUID: "owner", signingKeyFingerprint: "k0")
    private let first = SurfaceActor(identityUUID: "first", signingKeyFingerprint: "k1")
    private let second = SurfaceActor(identityUUID: "second", signingKeyFingerprint: "k2")
    private let guest = SurfaceActor(identityUUID: "guest", signingKeyFingerprint: "k3")
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("surface-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    /// A new journal on the same directory is what a restart looks like.
    private func journal(id: String = "cell-1/page", at time: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> SurfaceJournal {
        SurfaceJournal(surfaceID: id, owner: owner, storage: DirectorySurfaceJournalStorage(directory: directory), now: { time }) {
            $0.contains("INVALID") ? "not a page" : nil
        }
    }

    private func entries() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            result[name] = try Data(contentsOf: directory.appendingPathComponent(name))
        }
        return result
    }

    private func assertThrows<T>(
        _ expected: SurfaceEditingError, file: StaticString = #filePath, line: UInt = #line, _ work: () async throws -> T
    ) async {
        do {
            _ = try await work()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? SurfaceEditingError, expected, file: file, line: line)
        }
    }

    private func setUpHouse(_ rule: SurfaceApprovalRule, governance: OwnerQuorum = .one) async throws {
        let applied = try await journal().proposeAgreement(
            SurfaceAgreement(editors: [first, second], approvers: [first, second], publishing: rule, governance: governance), by: owner)
        XCTAssertTrue(applied)
    }

    // MARK: Drafts, publication and versions

    func testDraftIsNotPublicAndRestoreSurvivesRestartWithoutChangingEarlierEntries() async throws {
        try await journal().importExisting("one", by: owner)
        try await setUpHouse(.one)
        try await journal().saveDraft("two", expectedVersion: 1, by: first)
        var visible = try await journal().published()
        XCTAssertEqual(visible?.configurationJSON, "one")
        try await journal().publish(version: 2, by: first)
        visible = try await journal().published()
        XCTAssertEqual(visible?.configurationJSON, "two")

        let before = try entries()
        let restored = try await journal().restore(version: 1, expectedVersion: 2, by: second)
        XCTAssertEqual(restored.number, 3)
        XCTAssertEqual(restored.restoredFrom, 1)
        try await journal().publish(version: 3, by: second)
        visible = try await journal().published()
        XCTAssertEqual(visible?.configurationJSON, "one")

        let after = try entries()
        XCTAssertEqual(after.count, before.count + 2)
        for (name, data) in before { XCTAssertEqual(after[name], data, name) }
        let workspace = try await journal().workspace(for: second)
        XCTAssertEqual(workspace.versions.map(\.configurationJSON), ["one", "two", "one"])
    }

    func testStaleSaveAndPublishAreRefusedAndWriteNothing() async throws {
        try await setUpHouse(.one)
        try await journal().saveDraft("one", expectedVersion: nil, by: first)
        let before = try entries()
        await assertThrows(.staleVersion(expected: nil, actual: 1)) { try await self.journal().saveDraft("x", expectedVersion: nil, by: self.second) }
        try await journal().saveDraft("two", expectedVersion: 1, by: second)
        await assertThrows(.staleVersion(expected: 1, actual: 2)) { try await self.journal().publish(version: 1, by: self.first) }
        XCTAssertEqual(try entries().count, before.count + 1)
    }

    func testSimultaneousSavesKeepExactlyOneAndLoseNoStoredVersion() async throws {
        try await setUpHouse(.one)
        try await journal().saveDraft("start", expectedVersion: nil, by: first)
        let before = try entries()
        let journals = (0..<20).map { _ in journal() }
        let author = first
        let saved = await withTaskGroup(of: Bool.self) { group -> Int in
            for (index, journal) in journals.enumerated() {
                group.addTask {
                    do { _ = try await journal.saveDraft("draft \(index)", expectedVersion: 1, by: author); return true } catch { return false }
                }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        XCTAssertEqual(saved, 1)
        let after = try entries()
        XCTAssertEqual(after.count, before.count + 1)
        for (name, data) in before { XCTAssertEqual(after[name], data, name) }
    }

    func testStorageRefusesToReplaceAndLeavesTheFirstContent() async throws {
        let storage = DirectorySurfaceJournalStorage(directory: directory)
        try await storage.create("a.json", data: Data("first".utf8))
        do {
            try await storage.create("a.json", data: Data("second".utf8))
            XCTFail("replaced")
        } catch { XCTAssertEqual(error as? SurfaceStorageError, .alreadyExists("a.json")) }
        let names = try await storage.names()
        XCTAssertEqual(names, ["a.json"])
        XCTAssertEqual(try entries(), ["a.json": Data("first".utf8)])
    }

    func testDamagedOrMissingEntryIsReportedAndNothingIsWrittenOnTop() async throws {
        try await setUpHouse(.one)
        try await journal().saveDraft("one", expectedVersion: nil, by: first)
        try await journal().saveDraft("two", expectedVersion: 1, by: first)
        let names = try entries().keys.sorted()
        let middle = directory.appendingPathComponent(names[1])
        let original = try Data(contentsOf: middle)

        for replacement in [Data("{".utf8), Data(String(decoding: original, as: UTF8.self).replacingOccurrences(of: "one", with: "ONE").utf8), nil] {
            if let replacement { try replacement.write(to: middle) } else { try FileManager.default.removeItem(at: middle) }
            let before = try entries()
            for attempt in 0..<2 {
                do {
                    if attempt == 0 { _ = try await journal().published() } else {
                        _ = try await journal().saveDraft("three", expectedVersion: 2, by: first)
                    }
                    XCTFail("the damage was hidden")
                } catch {
                    guard case .unreadable? = error as? SurfaceEditingError else { return XCTFail("\(error)") }
                }
            }
            XCTAssertEqual(try entries(), before)
        }
        try original.write(to: middle)
        let versions = try await journal().workspace(for: first).versions
        XCTAssertEqual(versions.count, 2)
    }

    func testInvalidConfigurationIsRefusedAndTheOldFileIsNotReadInTwice() async throws {
        await assertThrows(.invalidConfiguration("not a page")) { try await self.journal().importExisting("INVALID", by: self.owner) }
        XCTAssertEqual(try entries().count, 0)
        await assertThrows(.notAuthorized) { try await self.journal().importExisting("one", by: self.guest) }
        try await journal().importExisting("one", by: owner)
        await assertThrows(.notEmpty) { try await self.journal().importExisting("one", by: self.owner) }
        XCTAssertEqual(try entries().count, 1)
    }

    func testSurfacesInTheSameDirectoryStayApart() async throws {
        try await journal(id: "cell-1/page").importExisting("mine", by: owner)
        let other = try await journal(id: "cell-2/page").published()
        XCTAssertNil(other)
        try await journal(id: "cell-2/page").importExisting("theirs", by: owner)
        let mine = try await journal(id: "cell-1/page").published()
        XCTAssertEqual(mine?.configurationJSON, "mine")
    }

    // MARK: Who may do what

    func testOutsidersAndWithdrawnPeopleAreRefused() async throws {
        try await setUpHouse(.one)
        try await journal().saveDraft("one", expectedVersion: nil, by: second)
        let wrongKey = SurfaceActor(identityUUID: "second", signingKeyFingerprint: "other")
        for outsider in [guest, wrongKey] {
            await assertThrows(.notAuthorized) { try await self.journal().workspace(for: outsider) }
            await assertThrows(.notAuthorized) { try await self.journal().saveDraft("x", expectedVersion: 1, by: outsider) }
            await assertThrows(.notAuthorized) { try await self.journal().approve(version: 1, by: outsider) }
            await assertThrows(.notAuthorized) { try await self.journal().publish(version: 1, by: outsider) }
            await assertThrows(.notAuthorized) { try await self.journal().restore(version: 1, expectedVersion: 1, by: outsider) }
            await assertThrows(.notAuthorized) { try await self.journal().proposeAgreement(.ownerAlone(outsider), by: outsider) }
        }
        try await journal().proposeAgreement(SurfaceAgreement(editors: [first], approvers: [first]), by: owner)
        await assertThrows(.notAuthorized) { try await self.journal().saveDraft("x", expectedVersion: 1, by: self.second) }
        // The owner still reads everything and can let them back in.
        let kept = try await journal().workspace(for: owner)
        XCTAssertEqual(kept.versions.count, 1)
        try await setUpHouse(.one)
        try await journal().saveDraft("two", expectedVersion: 1, by: second)
    }

    func testOneAloneAnotherAndAll() async throws {
        try await setUpHouse(.one)
        try await journal().saveDraft("a", expectedVersion: nil, by: first)
        try await journal().publish(version: 1, by: first)

        try await setUpHouse(.another)
        try await journal().saveDraft("b", expectedVersion: 1, by: first)
        await assertThrows(.approvalMissing) { try await self.journal().publish(version: 2, by: self.first) }
        try await journal().publish(version: 2, by: second)

        try await setUpHouse(.all)
        try await journal().saveDraft("c", expectedVersion: 2, by: first)
        await assertThrows(.approvalMissing) { try await self.journal().publish(version: 3, by: self.first) }
        try await journal().approve(version: 3, by: second)
        try await journal().publish(version: 3, by: first)
        let last = try await journal().workspace(for: owner).publications.last
        XCTAssertEqual(last?.approvals, [first, second])
    }

    func testAnotherCannotBeAvoidedByLettingSomeoneElseSaveLast() async throws {
        try await setUpHouse(.another)
        try await journal().saveDraft("a", expectedVersion: nil, by: first)
        try await journal().saveDraft("a ", expectedVersion: 1, by: second)
        await assertThrows(.approvalMissing) { try await self.journal().publish(version: 2, by: self.first) }
        try await journal().approve(version: 2, by: second)
        try await journal().publish(version: 2, by: first)
    }

    func testApprovalDoesNotFollowALaterSaveOrOutliveTheRight() async throws {
        try await setUpHouse(.all)
        try await journal().saveDraft("a", expectedVersion: nil, by: first)
        try await journal().approve(version: 1, by: second)
        try await journal().saveDraft("b", expectedVersion: 1, by: first)
        await assertThrows(.approvalMissing) { try await self.journal().publish(version: 2, by: self.first) }

        try await journal().approve(version: 2, by: second)
        let third = SurfaceActor(identityUUID: "third", signingKeyFingerprint: "k4")
        try await journal().proposeAgreement(
            SurfaceAgreement(editors: [first], approvers: [first, third], publishing: .atLeast(2)), by: owner)
        await assertThrows(.approvalMissing) { try await self.journal().publish(version: 2, by: self.first) }
    }

    func testAgreementChangeCanNeedEveryoneAndTheOwnerCanAlwaysDecide() async throws {
        try await setUpHouse(.one, governance: .all)
        let proposal = SurfaceAgreement(editors: [first], approvers: [first])
        let alone = try await journal().proposeAgreement(proposal, by: first)
        XCTAssertFalse(alone)
        var workspace = try await journal().workspace(for: second)
        XCTAssertEqual(workspace.agreement.approvers, [first, second])
        let id = try XCTUnwrap(workspace.pendingAgreement?.id)
        let both = try await journal().approveAgreement(proposal: id, by: second)
        XCTAssertTrue(both)
        workspace = try await journal().workspace(for: owner)
        XCTAssertEqual(workspace.agreement, proposal)
        try await setUpHouse(.one)
    }

    func testAgreementNobodyCouldActUnderIsRefused() async throws {
        let impossible: [SurfaceAgreement] = [
            SurfaceAgreement(editors: [], approvers: [first]),
            SurfaceAgreement(editors: [first], approvers: []),
            SurfaceAgreement(editors: [first], approvers: [first], publishing: .another),
            SurfaceAgreement(editors: [first], approvers: [first], publishing: .atLeast(2)),
            SurfaceAgreement(editors: [first], approvers: [first], governance: .atLeast(2)),
            SurfaceAgreement(editors: [first], approvers: [first], retentions: [
                RetentionCondition(recordKind: "x", years: 0, start: .recordDate, timeZoneIdentifier: "Europe/Oslo", reason: "r")]),
        ]
        for agreement in impossible {
            do {
                try await journal().proposeAgreement(agreement, by: owner)
                XCTFail("accepted \(agreement)")
            } catch { XCTAssertTrue(error is SurfaceAgreementError, "\(error)") }
        }
        XCTAssertEqual(try entries().count, 0)
    }

    // MARK: Conditions on data

    func testAllergyDataNeedsValidationAndApproval() {
        var agreement = SurfaceAgreement(
            editors: [first, second], approvers: [first, second],
            validatedApprovals: [ValidatedApprovalCondition(dataKind: "allergens", rule: .one)])
        func result(_ validated: Bool, _ approvals: Set<SurfaceActor>) -> DataConfirmation {
            agreement.confirmation(dataKind: "allergens", author: second, validated: validated, approvals: approvals)
        }
        XCTAssertEqual(result(false, [first]), .validationMissing)
        XCTAssertEqual(result(true, []), .approvalMissing)
        XCTAssertEqual(result(true, [guest]), .approvalMissing)
        XCTAssertEqual(result(true, [second]), .confirmed)
        agreement.validatedApprovals[0].rule = .another
        XCTAssertEqual(result(true, [second]), .approvalMissing)
        XCTAssertEqual(result(true, [first]), .confirmed)
    }

    func testAccountingRecordsAreKeptFiveYearsAfterYearEndEvenWhenTheConditionIsRemoved() async throws {
        let iso = ISO8601DateFormatter()
        func date(_ text: String) throws -> Date { try XCTUnwrap(iso.date(from: text)) }
        let record = try date("2026-06-15T12:00:00Z")
        let end = try date("2031-12-31T23:00:00Z") // midnight in Oslo, 1 January 2032
        var agreement = SurfaceAgreement(editors: [first], approvers: [first], retentions: [
            RetentionCondition(recordKind: "voucher", years: 5, start: .endOfYear, timeZoneIdentifier: "Europe/Oslo", reason: "accounting")])
        try await journal(at: try date("2026-01-01T00:00:00Z")).proposeAgreement(agreement, by: owner)

        func decision(_ kind: String, _ recordDate: Date, at time: String) async throws -> DeletionDecision {
            try await journal(at: try date(time)).deletionDecision(recordKind: kind, recordDate: recordDate)
        }
        var answer = try await decision("voucher", record, at: "2031-12-31T22:59:59Z")
        XCTAssertEqual(answer, .retained(until: end, reason: "accounting"))
        answer = try await decision("voucher", record, at: "2031-12-31T23:00:00Z")
        XCTAssertEqual(answer, .allowed)
        answer = try await decision("note", record, at: "2027-01-01T00:00:00Z")
        XCTAssertEqual(answer, .allowed)

        agreement.retentions = []
        try await journal(at: try date("2027-01-01T00:00:00Z")).proposeAgreement(agreement, by: owner)
        answer = try await decision("voucher", record, at: "2027-02-01T00:00:00Z")
        XCTAssertEqual(answer, .retained(until: end, reason: "accounting"))
        answer = try await decision("voucher", try date("2027-01-15T00:00:00Z"), at: "2027-02-01T00:00:00Z")
        XCTAssertEqual(answer, .allowed)
    }
}
