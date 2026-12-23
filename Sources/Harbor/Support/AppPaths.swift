import Foundation

struct AppPaths: Sendable {
    let dataRoot: URL
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版" }
    static var root: URL {
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--data-root"), arguments.count > index + 1, arguments[index + 1].hasPrefix("/") {
            return URL(fileURLWithPath: arguments[index + 1])
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Harbor")
    }
    var containers: URL { dataRoot.appendingPathComponent("Containers") }
    var cache: URL { dataRoot.appendingPathComponent("Cache") }
    var requests: URL { dataRoot.appendingPathComponent("LaunchRequests") }
    var backups: URL { dataRoot.appendingPathComponent("ConfigurationBackups") }
}

enum ShippedResource: String, CaseIterable {
    case bootstrap = "bootstrap.sh"
    case displayProbe = "nier-display-probe.cs"
    case steamLibraryPrewarm = "steam-library-prewarm.exe"
    case windowCloser = "catalog-window-close.exe"

    func url(in application: Bundle = .main) -> URL? {
        var roots = [application.resourceURL]
        // The standalone close fixture places its bundle beside its driver.
        if self == .windowCloser { roots.append(application.executableURL?.deletingLastPathComponent()) }
        for root in roots.compactMap({ $0 }) {
            let packageURL = root.appendingPathComponent("Harbor_Harbor.bundle")
            if let file = Bundle(url: packageURL)?.url(forResource: rawValue, withExtension: nil, subdirectory: "Resources") {
                return file
            }
        }
        return nil
    }
}

enum Format {
    static func duration(_ seconds: TimeInterval) -> String {
        let value = max(0, Int(seconds)); return String(format: "%02d:%02d", value / 60, value % 60)
    }
    static func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
    static func path(_ value: String) -> String { value.replacingOccurrences(of: NSHomeDirectory(), with: "~") }
}
