import Foundation

/// Paths inside a wrapper, composed from its recorded spelling. Callers choose
/// how to normalize the paths they compare.
package struct WrapperLayout {
    let wrapperPath: String

    private static let steamDirectory = "Program Files (x86)/Steam"
    private static let steamExecutableName = "Steam.exe"
    package static let windowsSteamExecutable = "C:\\"
        + steamDirectory.replacingOccurrences(of: "/", with: "\\") + "\\" + steamExecutableName

    var contents: String { wrapperPath + "/Contents" }
    private var sharedSupport: String { contents + "/SharedSupport" }
    var launcher: String { contents + "/MacOS/launcher" }
    var prefix: String { sharedSupport + "/prefix" }
    var driveC: String { prefix + "/drive_c" }
    var dosDevices: String { Self.dosDevices(in: prefix) }
    static func dosDevices(in prefix: String) -> String { prefix + "/dosdevices" }
    package var wineRoot: String { sharedSupport + "/wine" }
    var wineExecutable: String { wineRoot + "/bin/wine" }
    var steamRoot: String { driveC + "/" + Self.steamDirectory }
    var steamExecutable: String { steamRoot + "/" + Self.steamExecutableName }
    var infoPlist: URL { URL(fileURLWithPath: contents + "/Info.plist") }
    var managedMarker: String { contents + "/HarborManagedRuntime" }
    var managedBaseline: URL { URL(fileURLWithPath: contents + "/HarborBaseline.plist") }

    package var hasExecutableLauncher: Bool { FileManager.default.isExecutableFile(atPath: launcher) }
    package var hasSteam: Bool { FileManager.default.fileExists(atPath: steamExecutable) }
    var wineExists: Bool { FileManager.default.fileExists(atPath: wineExecutable) }
}
