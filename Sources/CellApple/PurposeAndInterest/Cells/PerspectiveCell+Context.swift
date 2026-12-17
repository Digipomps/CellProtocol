// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors
@_spi(HAVENRuntime) import CellBase
import Foundation

extension PerspectiveCell: PerspectiveContextHost {
    public func loadContextStateData() async throws -> Data {
        try await getFileDataInCellDirectory(filename: "PerspectiveContext.json")
    }
    public func saveContextStateData(_ data: Data) async throws {
        try await writeFileDataInCellDirectory(fileData: data, filename: "PerspectiveContext.json")
    }
    public func contextPurposeReference(for reference: String) async -> String? {
        await resolveContextPurpose(reference)?.reference
    }
    private func resolveContextPurpose(_ reference: String) async -> Purpose? {
        if let purpose = await context.findPurposeByReference(reference) { return purpose }
        let active = await context.getActivePurposes(minWeight: 0, limit: Int.max)
        let known = active.compactMap { $0.value as? Purpose } + (await context.findPurpose(name: "*", weightedPurposes: []))
        return known.first { $0.reference == reference || PortableReference.make(kind: "purpose", localReference: $0.reference, name: $0.name) == reference }
    }
    func effectiveActivePurposes(minWeight: Double, limit: Int) async -> [Weight<Purpose>] {
        try? await connectContextSources(requester: storedOwnerIdentity)
        let overrides = (try? await currentContextSnapshot())?.0.purposeWeights ?? [:]
        var effective = [Weight<Purpose>]()
        for var weighted in await context.getActivePurposes(minWeight: 0, limit: Int.max) {
            let purpose = weighted.value as? Purpose
            let local = weighted.reference ?? purpose?.reference
            let portable = PortableReference.make(kind: "purpose", localReference: local, name: purpose?.name)
            if let override = local.flatMap({ overrides[$0] }) ?? portable.flatMap({ overrides[$0] }) { weighted.weight = override }
            if weighted.weight > 0 && weighted.weight >= minWeight { effective.append(weighted) }
        }
        let represented = Set(effective.compactMap { $0.reference ?? $0.value?.reference })
        for (reference, weight) in overrides where weight > 0 && weight >= minWeight && !represented.contains(reference) {
            if let purpose = await resolveContextPurpose(reference),
               !effective.contains(where: { ($0.reference ?? $0.value?.reference) == purpose.reference }) {
                effective.append(Weight<Purpose>(weight: weight, value: purpose))
            }
        }
        return Array(effective.sorted { $0.weight > $1.weight }.prefix(max(0, limit)))
    }
}
