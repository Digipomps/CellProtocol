// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@_spi(Testing) @testable import CellBase
@_spi(HAVENRuntime) @testable import CellApple

final class PortholeViewModelAvailabilityTests: XCTestCase {
    @MainActor
    func testStartupSnapshotReadsPersistedWorkspaceOnlyForItsOwner() async throws {
        let vault = MockIdentityVault()
        let ownerIdentity = await vault.identity(for: "startup-owner", makeNewIfNotFound: true)
        let otherIdentity = await vault.identity(for: "startup-outsider", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(ownerIdentity)
        let outsider = try XCTUnwrap(otherIdentity)
        let porthole = await OrchestratorCell(owner: owner)
        porthole.name = "StartupSnapshot-\(UUID().uuidString)"
        let directory = CellApple.getCellsDocumentsDirectory().appendingPathComponent(porthole.name, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let empty = try await porthole.savedStartupConfiguration(requester: owner)
        XCTAssertNil(empty)

        var workspace = CellConfiguration(name: "Saved workspace")
        workspace.skeleton = .Text(SkeletonText(text: "Saved layout"))
        let data = try JSONEncoder().encode(workspace)
        try await porthole.writeFileDataInCellDirectory(fileData: data, filename: porthole.cellConfigurationFilename)
        let restored = try await porthole.savedStartupConfiguration(requester: owner)
        XCTAssertEqual(restored?.uuid, workspace.uuid)
        XCTAssertEqual(restored?.name, workspace.name)
        XCTAssertNotNil(restored?.skeleton)

        do {
            _ = try await porthole.savedStartupConfiguration(requester: outsider)
            XCTFail("A different signing identity read the owner's saved layout")
        } catch {
            let afterDenial = try await porthole.getFileDataInCellDirectory(filename: porthole.cellConfigurationFilename)
            XCTAssertEqual(afterDenial, data)
        }
    }

    @MainActor
    func testInitializationRemainsIdleWhenPortholeIsUnavailable() async {
        let previousVault = CellBase.defaultIdentityVault
        let previousResolver = CellBase.defaultCellResolver
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()

        let vault = MockIdentityVault()
        CellBase.defaultIdentityVault = vault
        CellBase.defaultCellResolver = resolver
        try? await resolver.addCellResolve(
            name: "Porthole",
            cellScope: .scaffoldUnique,
            identityDomain: "private",
            type: GeneralCell.self
        )

        let viewModel = PortholeViewModel()
        await viewModel.initializationTask?.value

        XCTAssertNil(viewModel.portholeCell)

        CellBase.defaultIdentityVault = previousVault
        CellBase.defaultCellResolver = previousResolver
        await resolver.resetRuntimeStateForTesting()
    }

    /// `SkeletonNavigationBar` resolves cross-configuration item active state by
    /// comparing `activeConfigurationName` against this property, so it must track
    /// whichever `CellConfiguration` was most recently applied.
    @MainActor
    func testApplyCellConfigurationUpdatesCurrentConfigurationName() {
        let viewModel = PortholeViewModel()
        XCTAssertNil(viewModel.currentConfigurationName)

        let configuration = CellConfiguration(name: "Co-Pilot Chat")
        viewModel.applyCellConfiguration(cellConfiguration: configuration)

        XCTAssertEqual(viewModel.currentConfigurationName, "Co-Pilot Chat")
        XCTAssertEqual(viewModel.skeleton?.id, configuration.skeleton?.id)
    }
}
