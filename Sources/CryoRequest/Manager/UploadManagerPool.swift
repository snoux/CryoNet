import Foundation
import Alamofire

// 多实例池，支持泛型队列
public actor CryoUploadManagerPool {
    public static let shared = CryoUploadManagerPool()
    private var managers: [String: AnyObject] = [:]

    /// 获取或创建指定 identifier 的泛型 CryoUploadManager
    /// - Parameters:
    ///   - identifier: 队列唯一标识
    ///   - uploadURL: 上传API
    ///   - parameters: 全局参数
    ///   - headers: HTTP头部
    ///   - maxConcurrentUploads: 最大并发上传数
    ///   - modelType: 必须传，保证泛型类型安全
    ///   - interceptor: 首次创建时使用的请求拦截器。
    ///   - tokenManager: 当前账号的凭证管理器，传入相同实例以合并并发刷新。
    ///   - session: 首次创建时使用的会话，默认 Session.default。
    ///   - logging: 首次创建时使用的日志配置，DEBUG 默认详细输出，Release 不输出。
    /// - Returns: 泛型 CryoUploadManager<Model>
    public func manager<Model: CryoJSONParseable>(
        for identifier: String,
        uploadURL: URL,
        parameters: [String: Any]? = nil,
        headers: HTTPHeaders? = nil,
        maxConcurrentUploads: Int = 3,
        modelType: Model.Type,
        interceptor: CryoDefaultInterceptor,
        tokenManager: CryoTokenManaging = CryoDefaultTokenManager(),
        session: Session = .default, logging: CryoLogConfiguration = .init()
    ) -> CryoUploadManager<Model> {
        if let exist = managers[identifier] as? CryoUploadManager<Model> {
            return exist
        }
        let manager = CryoUploadManager<Model>(
            identifier: identifier,
            uploadURL: uploadURL,
            parameters: parameters,
            headers: headers,
            maxConcurrentUploads: maxConcurrentUploads, interceptor: interceptor,
            tokenManager: tokenManager, session: session, logging: logging
        )
        managers[identifier] = manager
        return manager
    }

    /// 获取指定 identifier 的泛型 CryoUploadManager
    public func getManager<Model: CryoJSONParseable>(for identifier: String, modelType: Model.Type) -> CryoUploadManager<Model>? {
        managers[identifier] as? CryoUploadManager<Model>
    }

    /// 移除指定 identifier 的 CryoUploadManager
    public func removeManager<Model: CryoJSONParseable>(for identifier: String, modelType: Model.Type) async {
        if let manager = managers[identifier] as? CryoUploadManager<Model> {
            await manager.deleteAllTasks()
        }
        managers[identifier] = nil
    }
}
