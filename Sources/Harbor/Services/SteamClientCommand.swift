import Foundation
import HarborCore

enum SteamClientCommand {
    enum Action {
        case open, showLibrary, shutdown, game(String)

        var arguments: [String] {
            switch self {
            case .open: return []
            case .showLibrary: return ["steam://open/games"]
            case .shutdown: return ["-shutdown"]
            case .game(let id): return ["-applaunch", id]
            }
        }
    }

    static func command(_ action: Action, in container: ContainerRecord, requestID: UUID = UUID()) throws -> (executable: String, arguments: [String]) {
        if case .game(let id) = action, !SteamScanner.isAppID(id) {
            throw HarborError.invalid("Steam App ID 不合法。")
        }
        // Sikarugir's Wineskin compatibility mode accepts one file and ignores extra argv.
        // WScript passes the fixed Steam arguments directly, without starting cmd.exe.
        try FileManager.default.createDirectory(at: AppPaths.requests, withIntermediateDirectories: true)
        let file = AppPaths.requests.appendingPathComponent(requestID.uuidString + ".vbs")
        let flags = action.arguments.joined(separator: " ")
        let script = #"CreateObject("WScript.Shell").Run """\#(WrapperLayout.windowsSteamExecutable)"" \#(flags)", 1, False"#
        try Data((script + "\r\n").utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return (container.launcher, ["WSS-installer", file.path])
    }
}
