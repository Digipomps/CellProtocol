// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Dispatch
import Foundation

/// Bounded large stack for recursive Codable documents.
///
/// Swift concurrency workers and secondary threads run on a much smaller
/// stack than the main thread. Deeply nested Codable documents can overflow
/// it while encoding or decoding. `run` performs the work synchronously on a
/// dedicated thread with a fixed, larger stack and hands the result (or the
/// thrown error) back to the caller.
///
/// The calling thread blocks until the work is done, so the work is never
/// executed concurrently with its caller and no encoder is shared between
/// threads.
///
/// The name carries the `Cell` prefix on purpose: host packages already
/// export a type called `LargeStackCoding`, and a second public type of that
/// name here would make every unqualified use ambiguous in a module that
/// imports both. A host that wants the short name declares
/// `typealias LargeStackCoding = CellLargeStackCoding` in place of its own
/// copy.
public enum CellLargeStackCoding {
    /// Stack size of the dedicated thread.
    public static let stackSize = 8 * 1024 * 1024

    public static func encode<T: Encodable>(
        _ value: T,
        encoder: JSONEncoder = JSONEncoder()
    ) throws -> Data {
        try run { try encoder.encode(value) }
    }

    public static func decode<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        decoder: JSONDecoder = JSONDecoder()
    ) throws -> T {
        try run { try decoder.decode(type, from: data) }
    }

    /// Runs `work` synchronously on a thread with `stackSize` bytes of stack.
    public static func run<T>(_ work: @escaping () throws -> T) throws -> T {
        let job = LargeStackJob(work: work)
        let thread = Thread { job.execute() }
        thread.stackSize = stackSize
        thread.start()
        return try job.waitForResult()
    }
}

/// The caller blocks on the semaphore until the worker thread has written the
/// result, so the two threads never touch the job at the same time.
private final class LargeStackJob<T>: @unchecked Sendable {
    private let work: () throws -> T
    private let done = DispatchSemaphore(value: 0)
    private var result: Result<T, Error>?

    init(work: @escaping () throws -> T) {
        self.work = work
    }

    func execute() {
        result = Result { try work() }
        done.signal()
    }

    func waitForResult() throws -> T {
        done.wait()
        guard let result else {
            throw CellLargeStackCodingError.noResult
        }
        return try result.get()
    }
}

enum CellLargeStackCodingError: Error {
    case noResult
}
