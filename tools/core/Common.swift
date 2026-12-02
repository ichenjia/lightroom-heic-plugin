// Shared helpers for heictool and LiveKeySelector.

import CoreGraphics
import Foundation

public let toolVersion = "2.0.0"

public struct ToolError: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

// MARK: - JSON

/// Converts ImageIO / Foundation values into JSONSerialization-safe values.
public func jsonSafe(_ value: Any?) -> Any {
    guard let value = value else { return NSNull() }
    switch value {
    case let s as String:
        return s
    case let n as NSNumber:
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        return n.doubleValue.isFinite ? n : NSNull()
    case let d as NSDictionary:
        var o = [String: Any]()
        for (k, v) in d { o["\(k)"] = jsonSafe(v) }
        return o
    case let a as NSArray:
        return a.map { jsonSafe($0) }
    case let d as Data:
        return d.count <= 64 ? d.base64EncodedString() : "<\(d.count) bytes>"
    case let d as Date:
        return ISO8601DateFormatter().string(from: d)
    default:
        return "\(value)"
    }
}

public func jsonData(_ obj: Any, pretty: Bool = false) -> Data {
    var opts: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
    if pretty { opts.insert(.prettyPrinted) }
    return (try? JSONSerialization.data(withJSONObject: jsonSafe(obj), options: opts))
        ?? Data("{\"ok\":false,\"error\":\"json encoding failed\"}".utf8)
}

public func roundTo(_ x: Double, _ places: Int) -> Double {
    let m = pow(10, Double(places))
    return (x * m).rounded() / m
}

// MARK: - Concurrency helpers

/// Bridges an async throwing closure into synchronous code (used by the CLI and
/// by background worker threads; never call from the main thread of the app).
public func runBlocking<T>(_ body: @escaping () async throws -> T) throws -> T {
    let sem = DispatchSemaphore(value: 0)
    var result: Result<T, Error>!
    Task.detached {
        do { result = .success(try await body()) } catch { result = .failure(error) }
        sem.signal()
    }
    sem.wait()
    return try result.get()
}

/// Peak resident memory of this process in bytes (for benchmarks).
public func peakResidentBytes() -> UInt64 {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return UInt64(usage.ru_maxrss) // bytes on macOS
}

/// Current resident memory (bytes) of this process.
public func residentBytes() -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? UInt64(info.resident_size) : 0
}

public func monotonicSeconds() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1e9
}
