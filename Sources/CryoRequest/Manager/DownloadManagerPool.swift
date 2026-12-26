import Foundation
import Alamofire

/// 全局管理多个 CryoDownloadManager 实例（每个可设置并发数、任务隔离）
public actor CryoDownloadManagerPool {
    public static let shared = CryoDownloadManagerPool()
    private var managers: [String: CryoDownloadManager] = [:]

    /// 获取（或创建）指定 identifier 的 CryoDownloadManager
    /// - Parameters:
    ///   - identifier: 标识符（如 "default"、"image"、"video" 等）
    ///   - maxConcurrentDownloads: 并发数（首次创建时生效，已存在则忽略）
    ///   - interceptor: 首次创建时使用的请求拦截器。
    ///   - tokenManager: 当前账号的凭证管理器，传入相同实例以合并并发刷新。
    ///   - session: 首次创建时使用的会话，默认 Session.default。
    ///   - logging: 首次创建时使用的日志配置，DEBUG 默认详细输出，Release 不输出。
    /// - Returns: CryoDownloadManager 实例
    public func manager(for identifier: String, maxConcurrentDownloads: Int = 3,
                        session: Session = .default, interceptor: CryoRequestIntercepting? = nil,
                        tokenManager: CryoTokenManaging? = nil, logging: CryoLogConfiguration = .init()) -> CryoDownloadManager {
        if let exist = managers[identifier] {
            return exist
        }
        let manager = CryoDownloadManager(identifier: identifier, maxConcurrentDownloads: maxConcurrentDownloads,
                                      interceptor: interceptor, tokenManager: tokenManager, session: session, logging: logging)
        managers[identifier] = manager
        return manager
    }
    
    /// 获取指定 identifier 的 CryoDownloadManager（不存在不创建，返回 nil）
    public func getManager(for identifier: String) -> CryoDownloadManager? {
        managers[identifier]
    }

    /// 获取所有已创建的 CryoDownloadManager
    public func allManagers() -> [CryoDownloadManager] {
        Array(managers.values)
    }
    
    /// 移除指定 identifier 的 CryoDownloadManager
    /// - Parameters:
    ///   - identifier: CryoDownloadManager  的  identifier
    ///   - shouldDeleteFile: 是否同时删除已下载的文件,默认不删除
    public func removeManager(
        for identifier: String,
        shouldDeleteFile:Bool = false
    ) async {
        if let manager = managers[identifier] {
            await manager.removeAllTasks(shouldDeleteFile:shouldDeleteFile)
        }
        managers[identifier] = nil
    }
    
    /// 移除全部 CryoDownloadManager
    /// - Parameter shouldDeleteFile: 是否同时删除已下载的文件,默认不删除
    public func removeAll(shouldDeleteFile:Bool = false) async {
        for manager in allManagers() {
            await manager.removeAllTasks(shouldDeleteFile:shouldDeleteFile)
        }
        managers.removeAll()
    }
}
