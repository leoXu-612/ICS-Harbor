import Darwin
import Foundation
import HarborCore
@testable import Harbor

@main enum Driver {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count == 4, let pid = Int32(args[3]) else { exit(2) }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        _ = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        let sampled = Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
        let expected = ProcessInfo.processInfo.environment["STALE_FIXTURE"] == "1" ? sampled.addingTimeInterval(-1) : sampled
        do {
            try await CatalogWindowCloser.request(container: ContainerRecord(name: "Synthetic", wrapperPath: args[1]),
                                                  executable: args[2], hostPID: pid, expectedStartedAt: expected)
            print("queued")
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
    }
}
