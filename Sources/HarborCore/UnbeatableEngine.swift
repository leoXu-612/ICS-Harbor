import Darwin
import Foundation

/// WS11 and the original WS12 trade places in one filesystem operation. The
/// prefix, launcher path and Wine process ownership never move. The marker on
/// WS11 moves with it, so restoring WS12 also works after restarting Harbor.
package struct UnbeatableEngine: Sendable {
    let container: ContainerRecord
    let active: URL
    let standby: URL
    private let marker = ".harbor-unbeatable"

    package init(_ container: ContainerRecord) {
        self.container = container
        active = URL(fileURLWithPath: container.layout.wineRoot, isDirectory: true)
        standby = active.deletingLastPathComponent().appendingPathComponent("harbor-wine-alternate", isDirectory: true)
    }

    private var isActive: Bool {
        FileManager.default.fileExists(atPath: active.appendingPathComponent(marker).path)
    }

    package func needsPreparation() throws -> Bool {
        try checkOwnership()
        guard !isActive, !FileManager.default.fileExists(atPath: standby.path) else { return false }
        try checkEngine(active, compatibility: false)
        try checkDXMT()
        return true
    }

    @discardableResult
    package func select(compatibility: Bool, requireIdle: () throws -> Void) throws -> Bool {
        // Never manage an external wrapper, even if graphics access was granted.
        if !compatibility && (container.origin != .managed || !isActive) { return false }
        try checkOwnership()
        if compatibility { try checkDXMT() }
        let current = isActive
        try checkEngine(active, compatibility: current)
        try checkEngine(standby, compatibility: !current)
        guard current != compatibility else { return false }
        try requireIdle()
        guard renamex_np(active.path, standby.path, UInt32(RENAME_SWAP)) == 0 else {
            throw HarborError.unavailable("无法交换 Wine 引擎目录，原目录保持不变。请检查磁盘权限和文件系统。")
        }
        return true
    }

    private func checkOwnership() throws {
        let wrapper = URL(fileURLWithPath: container.wrapperPath, isDirectory: true).resolvingSymlinksInPath()
        let support = wrapper.appendingPathComponent("Contents/SharedSupport", isDirectory: true)
        guard RuntimeControl.hasManagedOwnership(container),
              active.deletingLastPathComponent().resolvingSymlinksInPath().path == support.path else {
            throw HarborError.protected("无法确认托管环境及引擎目录的归属，未切换 Wine 引擎。")
        }
    }

    private func checkDXMT() throws {
        let base = container.layout.contents + "/Frameworks/renderer/dxmt/wine/"
        let files = ["x86_64-windows/d3d11.dll", "x86_64-windows/dxgi.dll",
                     "x86_64-windows/winemetal.dll", "x86_64-unix/winemetal.so"]
        guard files.allSatisfy({ FileManager.default.isReadableFile(atPath: base + $0) }) else {
            throw HarborError.unavailable("此环境缺少 DXMT 图形组件，未切换兼容引擎。请检查运行环境或关闭存档兼容模式。")
        }
    }

    private func checkEngine(_ directory: URL, compatibility: Bool) throws {
        let fm = FileManager.default
        let revision = compatibility ? 0 : 1
        let tag = directory.appendingPathComponent(marker).path
        // URL resource values may describe the previous occupant of a slot.
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              fm.isExecutableFile(atPath: directory.appendingPathComponent("bin/wine").path),
              fm.isExecutableFile(atPath: directory.appendingPathComponent("bin/wineserver").path),
              RuntimeControl.markerMatches(at: directory.appendingPathComponent("version").path,
                                           expected: "wine sikarugir 11.0 (revision \(revision))"),
              fm.fileExists(atPath: directory.appendingPathComponent("no_d3dmetal").path) == compatibility,
              compatibility ? RuntimeControl.markerMatches(at: tag, expected: container.id.uuidString) : !fm.fileExists(atPath: tag) else {
            throw HarborError.protected("Wine 引擎不完整或版本不匹配。请检查此环境的 WS12 原引擎与 WS11 兼容引擎，未覆盖文件。")
        }
    }
}
