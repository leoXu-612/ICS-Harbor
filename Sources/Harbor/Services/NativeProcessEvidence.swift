import Darwin
import Foundation

enum NativeProcessEvidence {
    struct StartTime: Equatable, Sendable {
        let seconds: UInt64
        let microseconds: UInt64
    }

    static func startTime(_ pid: Int32) -> StartTime? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return StartTime(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }

    static func executablePath(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    static func resolvedExecutablePath(_ pid: Int32) -> String? {
        executablePath(pid).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
    }
}
