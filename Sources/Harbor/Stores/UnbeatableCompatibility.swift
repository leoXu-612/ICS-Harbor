import Foundation
import HarborCore

extension AppModel {
    func prepareUnbeatableEngine(in container: ContainerRecord, owner: TaskOwner,
                                 authorized: @escaping @MainActor @Sendable () -> Bool) async throws -> Bool {
        let needsEngine = try await Task.detached(priority: .userInitiated) {
            try UnbeatableEngine(container).needsPreparation()
        }.value
        guard needsEngine else { return false }
        guard let bootstrap = ShippedResource.bootstrap.url() else {
            throw HarborError.unavailable("兼容模式准备脚本缺失，请重新安装完整的 Harbor。")
        }
        let id = owner.id
        let title = "正在准备 UNBEATABLE 兼容引擎（约 160 MiB）"
        guard authorized(), let permit = taskRegistry.reserveSpawn(activityID: id, title: title, requestName: nil,
                                                                   locksScope: true, for: owner) else {
            throw CancellationError()
        }
        defer {
            permit.publishSubmission()
            _ = taskRegistry.finishSpawn(permit, activityID: id, owner: owner)
        }
        let storage = storage
        let cache = paths.cache
        let spawned = try await Task.detached(priority: .userInitiated) { [weak self] in
            var env = ProcessInfo.processInfo.environment
            env["HARBOR_APP_DIR"] = container.wrapperPath
            env["HARBOR_CACHE_DIR"] = cache.path
            env["HARBOR_CONTAINER_ID"] = container.id.uuidString
            return try await CommandTransport.spawn(
                executable: "/bin/bash", arguments: [bootstrap.path, "prepare-unbeatable"], environment: env,
                log: nil, storage: storage, permit: permit, authorized: authorized, beforeSpawn: {
                    try RuntimeMaintenance.requireIdle(container, message: "准备兼容模式前请先正常退出此环境的 Steam 和其他 Windows 程序。")
                }, output: { [weak self] update in
                    Task { @MainActor in self?.appendLog(update, id: id, owner: owner) }
                })
        }.value
        permit.publishSubmission()
        notice = title
        defer { if notice == title { notice = nil } }
        for await status in spawned.exits {
            guard status == 0 else {
                throw HarborError.unavailable("兼容引擎准备失败。请在「任务与诊断」检查下载和校验记录，原引擎未切换。")
            }
        }
        return true
    }
}
