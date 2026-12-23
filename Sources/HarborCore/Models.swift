import Foundation

public enum ContainerOrigin: String, Codable, Sendable { case linked, managed }
public enum ContainerPurpose: String, Codable, CaseIterable, Sendable { case applications, steam }
public struct ContainerRecord: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var wrapperPath: String
    public var origin: ContainerOrigin
    public var createdAt: Date
    public var purpose: ContainerPurpose?
    public init(id: UUID = UUID(), name: String, wrapperPath: String, origin: ContainerOrigin = .linked, createdAt: Date = Date()) {
        self.id = id; self.name = name; self.wrapperPath = wrapperPath; self.origin = origin; self.createdAt = createdAt
    }
    package var layout: WrapperLayout { WrapperLayout(wrapperPath: wrapperPath) }
    public var prefix: String { layout.prefix }
    public var launcher: String { layout.launcher }
    public var steamRoot: String { layout.steamRoot }
    public var steamExecutable: String { layout.steamExecutable }
    public var displayOrigin: String { origin == .linked ? "只读接入" : "Harbor 托管" }
    public var preparesSteam: Bool { purpose != .applications }
}

public enum GameAvailability: String, Codable, Sendable {
    case ready, offline, incomplete, missing
    public var title: String {
        switch self { case .ready: return "已安装"; case .offline: return "磁盘离线"; case .incomplete: return "安装未完成"; case .missing: return "文件待确认" }
    }
}
public struct GameRecord: Identifiable, Codable, Hashable, Sendable {
    public var id: String { containerID.uuidString + ":" + appID }
    public var containerID: UUID
    public var appID: String
    public var name: String
    public var libraryID: String
    public var libraryWindowsPath: String
    public var installDirectory: String?
    public var sizeOnDisk: Int64
    public var buildID: String?
    public var availability: GameAvailability
    public var coverPath: String?
    public var heroPath: String?
    public var windowsGamePath: String? {
        guard let installDirectory else { return nil }
        return libraryWindowsPath + "\\steamapps\\common\\" + URL(fileURLWithPath: installDirectory).lastPathComponent
    }
}

public struct LibraryRecord: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var containerID: UUID
    public var windowsPath: String
    public var unixPath: String?
    public var drive: String
    public var mappedTarget: String?
    public var isOnline: Bool
    public var registeredCount: Int
}

public struct DriveBinding: Identifiable, Codable, Hashable, Sendable {
    public var id: String { containerID.uuidString + ":" + letter }
    public var containerID: UUID
    public var letter: String
    public var volumeUUID: String
    public var volumeName: String
    public var relativeRoot: String
    public init(containerID: UUID, letter: String, volumeUUID: String, volumeName: String, relativeRoot: String = "") {
        self.containerID = containerID; self.letter = letter; self.volumeUUID = volumeUUID; self.volumeName = volumeName; self.relativeRoot = relativeRoot
    }
}
public struct MountedVolume: Identifiable, Hashable, Sendable {
    public var id: String { uuid ?? path }
    public var name: String
    public var path: String
    public var uuid: String?
    public var availableBytes: Int64?
    public init(name: String, path: String, uuid: String?, availableBytes: Int64? = nil) { self.name = name; self.path = path; self.uuid = uuid; self.availableBytes = availableBytes }
}

public enum TaskState: String, Codable, Sendable { case running, succeeded, failed, requested }
public struct ActivityRecord: Identifiable, Codable, Sendable {
    public var id: UUID = UUID()
    public var title: String
    public var detail: String
    public var state: TaskState
    public var createdAt: Date = Date()
    public var log: String = ""
    public var launch: LaunchProgress?
    public init(title: String, detail: String = "", state: TaskState = .running) { self.title = title; self.detail = detail; self.state = state }

    package mutating func applyLaunchSnapshot(_ progress: LaunchProgress) {
        launch = progress
        detail = progress.heading + "。" + progress.explanation
        switch progress.outcome {
        case .failed:
            state = .failed
        case .windowDetected:
            state = .succeeded
        case .exited where progress.isStandalone:
            state = .succeeded
        case .pending, .stopped, .exited:
            state = .requested
        }
    }

    package mutating func recordTaskExit(_ status: Int32, requested: Bool, success: String) {
        if status == 0 {
            state = requested ? .requested : .succeeded
            detail = success
        } else {
            state = .failed
            detail = "任务未完成（退出码 \(status)）。原文件保留，可查看日志后重试。"
        }
    }

    package mutating func markRequestSubmitted() {
        if state == .running { state = .requested }
    }
}
public struct AppState: Codable, Sendable {
    public var schema: Int = 1
    public var containers: [ContainerRecord] = []
    public var presets: [String: GamePreset] = [:]
    public var previousPresets: [String: GamePreset] = [:]
    public var favorites: Set<String> = []
    public var bindings: [DriveBinding] = []
    public var activity: [ActivityRecord] = []
    // Optional so states written before standalone applications remain readable.
    public var contentKinds: [String: CatalogKind]?
    public var applications: [WindowsApplication]?
    public var lastLaunchedAt: [String: Date]?
    public init() {}

    package mutating func prependActivity(_ record: ActivityRecord) {
        activity.insert(record, at: 0)
        if activity.count > 80 { activity.removeLast(activity.count - 80) }
    }

    package mutating func beginTaskActivity(title: String, reusing activityID: UUID?) -> UUID {
        // An existing request keeps its identity even after its history row is evicted.
        if let activityID { return activityID }
        let record = ActivityRecord(title: title, detail: "正在执行…")
        prependActivity(record)
        return record.id
    }

    package mutating func interruptActivities() {
        for index in activity.indices {
            if activity[index].state == .running {
                activity[index].state = .failed
                activity[index].detail = "上次会话未记录任务结束。已下载文件保留，请检查后重试；不会自动重建容器。"
            }
            if activity[index].launch?.isPending == true {
                activity[index].launch?.stop(at: Date())
                activity[index].detail = "Harbor 上次会话已结束，旧启动请求未自动重发。"
            }
        }
    }
}

public enum HarborError: LocalizedError {
    case invalid(String), unavailable(String), protected(String)
    public var errorDescription: String? { switch self { case .invalid(let s), .unavailable(let s), .protected(let s): return s } }
}
