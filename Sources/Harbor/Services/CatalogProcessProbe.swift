import CoreGraphics
import Darwin
import Foundation
import HarborCore

enum CatalogProcessProbe {
    /// Supply the full catalog and ALL registered containers, even those with
    /// no catalog rows. Global enumeration failure throws. A missing key means
    /// no observed process; [] means uncertain; only a singleton identifies a
    /// close target. Re-sample and compare PID, executable and start before use.
    static func snapshot(games: [GameRecord], applications: [WindowsApplication],
                         containers: [ContainerRecord]) throws -> [String: [CatalogLiveProcess]] {
        guard !games.isEmpty || !applications.isEmpty else { return [:] }
        let matcher = CatalogProcessMatcher(games: games, applications: applications, containers: containers)
        let began = Date()
        let entries = try processList()
        let windows = windowOwners()
        return matcher.match(entries, windowPIDs: windows) { pid in
            var path = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_start_tvsec > 0, info.pbi_start_tvusec < 1_000_000 else { return nil }
            let start = Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
            // A replacement PID cannot inherit the comm read by ps. A process
            // born during this sample can safely be identified on the next one.
            guard start < began else { return nil }
            return (String(cString: path), start)
        }
    }

    static func processList() throws -> [ProcessEntry] {
        let ps = Process(), pipe = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-Aww", "-o", "pid=,comm="]
        ps.standardOutput = pipe
        ps.standardError = FileHandle.nullDevice
        try ps.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        guard ps.terminationReason == .exit, ps.terminationStatus == 0,
              let output = String(data: bytes, encoding: .utf8) else {
            throw HarborError.unavailable("无法读取系统进程列表。")
        }
        return try CatalogProcessMatcher.parseProcessList(output)
    }

    private static func windowOwners() -> Set<Int32> {
        // Include minimized/off-Space windows. Unavailable metadata affects
        // only hasWindow; even a process with no windows remains a candidate.
        let rows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        return Set((rows ?? []).compactMap { row in
            guard row[kCGWindowLayer as String] as? Int == 0 else { return nil }
            return row[kCGWindowOwnerPID as String] as? Int32
        })
    }
}
