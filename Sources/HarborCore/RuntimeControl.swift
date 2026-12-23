import Foundation

public enum RuntimeControl {
    private struct Approval: Codable { var containerID: UUID; var wrapperPath: String; var approvedAt: Date }
    private static func directory(_ container: ContainerRecord, root: URL) -> URL {
        root.appendingPathComponent("RuntimeControls").appendingPathComponent(container.id.uuidString)
    }
    private static func canonical(_ container: ContainerRecord) -> String {
        URL(fileURLWithPath: container.wrapperPath).standardizedFileURL.resolvingSymlinksInPath().path
    }
    static func markerMatches(at path: String, expected: String) -> Bool {
        (try? String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) == expected
    }
    package static func hasManagedOwnership(_ container: ContainerRecord) -> Bool {
        container.origin == .managed && markerMatches(at: container.layout.managedMarker, expected: container.id.uuidString)
    }
    // Managed records can configure presets before provisioning. Baseline access verifies ownership.
    package static func canCustomize(_ container: ContainerRecord, linkedAuthorized: @autoclosure () -> Bool) -> Bool {
        container.origin == .managed || linkedAuthorized()
    }
    public static func isAuthorized(_ container: ContainerRecord, root: URL) -> Bool {
        canCustomize(container, linkedAuthorized: hasLinkedApproval(container, root: root))
    }
    private static func hasLinkedApproval(_ container: ContainerRecord, root: URL) -> Bool {
        let folder = directory(container, root: root)
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("approval.json")),
              let approval = try? JSONDecoder().decode(Approval.self, from: data),
              approval.containerID == container.id, approval.wrapperPath == canonical(container),
              FileManager.default.fileExists(atPath: folder.appendingPathComponent("baseline.plist").path) else { return false }
        return true
    }
    /// Explicit opt-in creates a durable baseline; it never changes the wrapper.
    public static func authorizeLinked(_ container: ContainerRecord, root: URL, busy: Bool) throws {
        guard container.origin == .linked else { return }
        guard !busy else { throw HarborError.protected("请先正常退出这个环境中的 Steam 和其他 Windows 程序，再保存原始配置。") }
        if isAuthorized(container, root: root) { return }
        let target = directory(container, root: root)
        guard !FileManager.default.fileExists(atPath: target.path) else { throw HarborError.protected("已有不匹配的授权备份，未覆盖。请先检查备份路径。") }
        let source = try Data(contentsOf: container.layout.infoPlist)
        guard (try PropertyListSerialization.propertyList(from: source, format: nil)) is [String: Any] else { throw HarborError.invalid("环境配置不是有效的属性列表，未授权。") }
        let stage = target.deletingLastPathComponent().appendingPathComponent(".approval-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try source.write(to: stage.appendingPathComponent("baseline.plist"), options: .atomic)
        let approval = Approval(containerID: container.id, wrapperPath: canonical(container), approvedAt: Date())
        try JSONEncoder().encode(approval).write(to: stage.appendingPathComponent("approval.json"), options: .atomic)
        for name in ["baseline.plist", "approval.json"] { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stage.appendingPathComponent(name).path) }
        guard try Data(contentsOf: stage.appendingPathComponent("baseline.plist")) == source else { throw HarborError.unavailable("备份字节验证失败，原配置未改变。") }
        try FileManager.default.moveItem(at: stage, to: target)
    }
    public static func baseline(_ container: ContainerRecord, root: URL) throws -> [String: Any] {
        let file: URL
        if container.origin == .managed {
            guard hasManagedOwnership(container) else {
                throw HarborError.protected("托管标记不匹配，未修改运行时。")
            }
            file = container.layout.managedBaseline
        } else {
            guard isAuthorized(container, root: root) else { throw HarborError.protected("关联环境尚未允许图形参数管理。请先确认并备份原始配置。") }
            file = directory(container, root: root).appendingPathComponent("baseline.plist")
        }
        guard let dictionary = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any] else { throw HarborError.invalid("原始参数备份不可解析，未修改配置。") }
        return dictionary
    }
    public static func rendererName(_ dictionary: [String: Any]) -> String {
        (dictionary["D3DMETAL"] as? NSNumber)?.boolValue == true ? "D3DMetal" : (dictionary["DXVK"] as? NSNumber)?.boolValue == true ? "DXVK" : "DXMT"
    }
    public static func effectiveRenderer(_ preset: GamePreset, baseline: [String: Any]) -> String {
        preset.sessionRenderer == .inherit ? rendererName(baseline) : preset.sessionRenderer.title
    }
}

public struct DXMTCapabilities: Sendable {
    public var frameLimit: Bool
    public var forceSDR: Bool
    public var handleAltTab: Bool
    public let metalFXSpatial: Bool
    public let shaderCachePath: Bool
    public let logLevel: Bool

    public static func read(_ container: ContainerRecord) -> DXMTCapabilities {
        let root = container.layout.contents + "/Frameworks/renderer/dxmt/wine/"
        let windows: [(architecture: String, machine: UInt16)] = [
            ("x86_64-windows", 0x8664), ("i386-windows", 0x014c)
        ]
        func library(_ name: String, architecture: String) -> Data? {
            try? Data(contentsOf: URL(fileURLWithPath: root + architecture + "/" + name), options: .mappedIfSafe)
        }
        func libraries(_ name: String) -> [Data?] {
            windows.map { library(name, architecture: $0.architecture) }
        }
        func supports(_ key: String, in files: [Data?]) -> Bool {
            let symbol = Data(key.utf8)
            return files.allSatisfy { $0?.range(of: symbol) != nil }
        }

        let d3d11 = libraries("d3d11.dll")
        let dxgi = libraries("dxgi.dll")
        func supportsShaderCache() -> Bool {
            guard supports("DXMT_SHADER_CACHE_PATH\0", in: d3d11),
                  supports("DXMT_SHADER_CACHE\0", in: d3d11) else { return false }
            let cacheOperations = ["CacheReader_alloc_init", "CacheReader_get", "CacheWriter_alloc_init", "CacheWriter_set"]
            let windowsBridges = zip(windows, d3d11).allSatisfy { platform, consumer in
                guard let consumer, isPE(consumer, machine: platform.machine),
                      let bridge = library("winemetal.dll", architecture: platform.architecture),
                      isPE(bridge, machine: platform.machine) else { return false }
                return cacheOperations.allSatisfy { supports($0 + "\0", in: [bridge]) }
            }
            // The x86_64 Mach-O module serves both PE architectures via Wine's two call tables.
            let machOX86_64: [UInt8] = [0xcf, 0xfa, 0xed, 0xfe, 0x07, 0, 0, 0x01]
            guard windowsBridges, let native = library("winemetal.so", architecture: "x86_64-unix"),
                  native.starts(with: machOX86_64) else { return false }
            return (cacheOperations + ["__wine_unix_call_funcs", "__wine_unix_call_wow64_funcs"])
                .allSatisfy { supports($0 + "\0", in: [native]) }
        }
        return DXMTCapabilities(
            frameLimit: supports("d3d11.preferredMaxFrameRate", in: d3d11),
            forceSDR: supports("dxgi.forceSDR", in: dxgi),
            handleAltTab: supports("dxgi.handleAltTab", in: d3d11),
            metalFXSpatial: supports("DXMT_METALFX_SPATIAL_SWAPCHAIN", in: d3d11)
                && supports("d3d11.metalSpatialUpscaleFactor", in: d3d11),
            shaderCachePath: supportsShaderCache(),
            logLevel: supports("DXMT_LOG_LEVEL", in: d3d11) && supports("DXMT_LOG_LEVEL", in: dxgi)
        )
    }

    private static func isPE(_ data: Data, machine: UInt16) -> Bool {
        guard data.count >= 0x40, data.starts(with: [0x4d, 0x5a]) else { return false }
        let offset = data.withUnsafeBytes {
            Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0x3c, as: UInt32.self)))
        }
        guard offset >= 0x40, offset <= data.count - 6 else { return false }
        let header: [UInt8] = [0x50, 0x45, 0, 0, UInt8(truncatingIfNeeded: machine), UInt8(machine >> 8)]
        return data[offset..<(offset + header.count)].elementsEqual(header)
    }
    public func validate(_ preset: GamePreset, renderer: String) throws {
        guard preset.hasDXMTOverrides else { return }
        guard renderer == "DXMT" else { throw HarborError.invalid("当前后端不是 DXMT。请切换后端，或清除 DXMT 专用参数。") }
        guard (preset.frameLimit == .inherit || frameLimit),
              (preset.forceSDR == .inherit || forceSDR),
              (preset.handleAltTab == .inherit || handleAltTab),
              (preset.metalFXScale == .inherit || metalFXSpatial),
              (preset.dxmtShaderCache == .inherit || shaderCachePath),
              (preset.dxmtLogLevel == .inherit || logLevel) else {
            throw HarborError.unavailable("此环境的 DXMT 文件未包含所选参数，未应用。不会自动升级或替换图形组件。")
        }
    }
}
