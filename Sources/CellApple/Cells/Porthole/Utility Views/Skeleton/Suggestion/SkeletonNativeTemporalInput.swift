// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import SwiftUI
import CellBase

/// Native renderer for TimeInput and DateInput (skeleton-spec/1.0-utkast).
/// All rules live in CellBase (`SkeletonTimeInput` / `SkeletonDateInput`):
/// this view only draws a draft, and sends exactly one value on explicit confirm.
/// Opening, scrolling the picker and cancelling send nothing.
struct SkeletonNativeTemporalInput: View {
    enum Element {
        case time(SkeletonTimeInput)
        case date(SkeletonDateInput)

        var label: String? {
            switch self {
            case .time(let value): return value.label
            case .date(let value): return value.label
            }
        }
        var keypath: String {
            switch self {
            case .time(let value): return value.keypath
            case .date(let value): return value.keypath
            }
        }
        var allowsEmpty: Bool {
            switch self {
            case .time(let value): return value.effectiveAllowsEmpty
            case .date(let value): return value.effectiveAllowsEmpty
            }
        }
        var configurationErrors: [SkeletonTemporalConfigurationError] {
            switch self {
            case .time(let value): return value.configurationErrors
            case .date(let value): return value.configurationErrors
            }
        }
        func confirm(_ candidate: String?) -> Result<SkeletonTemporalConfirmation, SkeletonTemporalValidationError> {
            switch self {
            case .time(let value): return value.confirm(candidate)
            case .date(let value): return value.confirm(candidate)
            }
        }
        func sourceState(_ source: ValueType?) -> SkeletonTemporalSourceState {
            switch self {
            case .time(let value): return value.sourceState(source)
            case .date(let value): return value.sourceState(source)
            }
        }
        var isTime: Bool { if case .time = self { return true } else { return false } }
    }

    let element: Element
    let data: SkeletonRenderDataContext
    @EnvironmentObject private var viewModel: PortholeViewModel
    @Environment(\.skeletonNativeActionScope) private var scope
    @Environment(\.skeletonNativeActionHandler) private var handler

    @State private var source: SkeletonTemporalSourceState = .notLoaded
    @State private var draft: Date = Date()
    @State private var hasDraft = false
    @State private var message: String?
    @State private var sending = false

    /// Contract values carry no time zone. Converting through a fixed UTC
    /// Gregorian calendar keeps the wall-clock components unchanged; the picker
    /// is shown in the same calendar and zone, with the user's locale.
    private static let contractCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    var body: some View {
        let configurationErrors = element.configurationErrors
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                #if os(tvOS)
                // tvOS has no DatePicker: show the value; confirm resends it unchanged.
                Text("\(element.label ?? "") \(contractString(from: draft))")
                #else
                if element.isTime {
                    DatePicker(element.label ?? "", selection: draftBinding, displayedComponents: .hourAndMinute)
                } else {
                    DatePicker(element.label ?? "", selection: draftBinding, displayedComponents: .date)
                }
                #endif
                Button("Bekreft") { confirm(contractString(from: draft)) }
                    .disabled(!configurationErrors.isEmpty || sending)
                if hasDraft {
                    Button("Avbryt") { resetDraft() }
                        .disabled(sending)
                }
                if element.allowsEmpty {
                    Button("Tøm") { confirm(nil) }
                        .disabled(!configurationErrors.isEmpty || sending)
                }
            }
            .environment(\.calendar, Self.contractCalendar)
            .environment(\.timeZone, Self.contractCalendar.timeZone)

            sourceLine
            ForEach(Array(configurationErrors.enumerated()), id: \.offset) { _, error in
                Text(error.message).font(.caption).foregroundColor(.red)
            }
            if let message {
                Text(message).font(.caption).foregroundColor(.red)
            }
        }
        .task(id: data.signature + String(viewModel.localMutationVersion)) {
            await loadSource()
        }
    }

    @ViewBuilder
    private var sourceLine: some View {
        switch source {
        case .notLoaded:
            Text("Ikke lastet").font(.caption).foregroundStyle(.secondary)
        case .empty:
            Text("Tom").font(.caption).foregroundStyle(.secondary)
        case .valid:
            EmptyView()
        case .invalid(let raw, let reason):
            Text("Ugyldig lagret verdi \((try? raw.jsonString()) ?? ""): \(reason.message)")
                .font(.caption)
                .foregroundColor(.orange)
        }
    }

    private var draftBinding: Binding<Date> {
        Binding(get: { draft }, set: { next in
            draft = next
            hasDraft = true
            message = nil
        })
    }

    private var currentValidValue: String? {
        if case .valid(let value) = source { return value }
        return nil
    }

    private func loadSource() async {
        let value: ValueType?
        if let local = data.resolve(element.keypath) {
            value = local
        } else if scope == nil {
            value = await nativeRead(element.keypath, viewModel: viewModel)
        } else {
            value = nil
        }
        source = element.sourceState(value)
        if !hasDraft, let valid = currentValidValue, let date = date(from: valid) {
            draft = date
        }
    }

    private func resetDraft() {
        hasDraft = false
        message = nil
        if let valid = currentValidValue, let date = date(from: valid) { draft = date }
    }

    private func confirm(_ candidate: String?) {
        switch element.confirm(candidate) {
        case .failure(let error):
            // The draft is kept; nothing is sent.
            message = error.message
        case .success(let confirmation):
            sending = true
            message = nil
            Task {
                defer { sending = false }
                do {
                    _ = try await skeletonNativeSend(
                        keypath: confirmation.targetKeypath,
                        payload: confirmation.payload,
                        scope: scope,
                        handler: handler,
                        viewModel: viewModel
                    )
                    hasDraft = false
                    viewModel.markLocalMutation()
                } catch {
                    message = error.localizedDescription
                }
            }
        }
    }

    private func contractString(from date: Date) -> String {
        let calendar = Self.contractCalendar
        if element.isTime {
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        }
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 1, parts.month ?? 1, parts.day ?? 1)
    }

    private func date(from contract: String) -> Date? {
        var components = DateComponents()
        if element.isTime {
            guard let time = SkeletonLocalTime.parse(contract) else { return nil }
            components.year = 2000; components.month = 1; components.day = 1
            components.hour = time.hour; components.minute = time.minute
        } else {
            guard let day = SkeletonLocalDate.parse(contract) else { return nil }
            components.year = day.year; components.month = day.month; components.day = day.day
            components.hour = 12
        }
        return Self.contractCalendar.date(from: components)
    }
}
