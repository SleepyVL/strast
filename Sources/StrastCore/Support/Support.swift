import Foundation
#if os(macOS)
import SystemConfiguration
#elseif os(iOS)
import UIKit
#endif

//Clock in microseconds that only goes forward, unlike the wall clock
//Same one CoreMedia and ScreenCaptureKit use so the times can be compared
public enum HostClock
{
    public static func nowMicros() -> Int64
    {
        Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000)
    }
}

public enum Log //Timestamped log lines
{
    private static let formatter: DateFormatter =
    {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX") //Stops macOS swapping in a 12 hour clock
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
    private static let lock = NSLock()

    public static func info(_ message: String)
    {
        lock.lock()
        defer
        {
            lock.unlock()
        }
        print("[\(formatter.string(from: Date()))] \(message)")
    }
}

public enum DeviceInfo //Device name for hellos and Bonjour
{
    public static var name: String
    {
        #if os(macOS)
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty //Computer Name from System Settings
        {
            return name
        }
        return ProcessInfo.processInfo.hostName
        #elseif os(iOS)
        return UIDevice.current.name //Just "iPad" since iOS 16 without a special entitlement, fine for logs
        #else
        return ProcessInfo.processInfo.hostName
        #endif
    }
}

public enum Format //Formats byte counts and rates for logs
{
    public static func megabits(perSecond bytes: Double) -> String
    {
        String(format: "%.1f Mbit/s", bytes * 8 / 1_000_000)
    }

    public static func kilobytes(_ bytes: UInt64) -> String
    {
        String(format: "%.0f KB", Double(bytes) / 1024)
    }
}

//Small command line reader so the tools don't need a package for it
public struct ArgumentError: Error, CustomStringConvertible
{
    public let description: String

    public init(_ description: String)
    {
        self.description = description
    }
}

public struct ArgumentList
{
    private var items: [String]

    public init<S: Sequence>(_ arguments: S) where S.Element == String
    {
        items = Array(arguments)
    }

    public mutating func next() -> String?
    {
        items.isEmpty ? nil : items.removeFirst()
    }

    //The value after a flag, like "--fps 60"
    public mutating func value(for flag: String) throws -> String
    {
        guard let value = next(), !value.hasPrefix("--") else
        {
            throw ArgumentError("\(flag) needs a value")
        }
        return value
    }

    public mutating func intValue(for flag: String, in range: ClosedRange<Int>) throws -> Int
    {
        let text = try value(for: flag)
        guard let number = Int(text), range.contains(number) else
        {
            throw ArgumentError("\(flag) must be a whole number from \(range.lowerBound) to \(range.upperBound), got \"\(text)\"")
        }
        return number
    }

    public mutating func doubleValue(for flag: String, in range: ClosedRange<Double>) throws -> Double
    {
        let text = try value(for: flag)
        guard let number = Double(text), range.contains(number) else
        {
            throw ArgumentError("\(flag) must be a number from \(range.lowerBound) to \(range.upperBound), got \"\(text)\"")
        }
        return number
    }
}
