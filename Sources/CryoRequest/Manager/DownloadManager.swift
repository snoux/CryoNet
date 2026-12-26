import Foundation
import Alamofire

#if canImport(Photos)
import Photos
#endif

// MARK: - 下载任务状态
/// 下载任务的状态枚举。
///
/// 定义了下载任务在其生命周期中可能经历的各种状态。
public enum CryoDownloadState: String {
    /// 任务处于等待状态，尚未开始下载或已完成。
    case idle
    /// 任务正在进行下载。
    case downloading
    /// 任务已暂停，可以恢复。
    case paused
    /// 任务已成功完成下载。
    case completed
    /// 任务下载失败。
    case failed
    /// 任务已被取消。
    case cancelled
}

// MARK: - 批量/全部下载的整体状态
/// 批量或全部下载任务的整体状态枚举。
///
/// 用于表示一组下载任务的聚合状态，方便UI层进行整体展示和控制。
public enum CryoDownloadBatchState: String {
    /// 没有下载任务，或者所有任务都处于非活动状态。
    case idle
    /// 所有未完成的任务都在下载中。
    case downloading
    /// 所有未完成的任务都处于暂停状态。
    case paused
    /// 所有未取消的任务都已成功完成。
    case completed
}

// MARK: - 下载任务信息
/// 下载任务的信息结构体。
///
/// 该结构体用于管理和展示下载任务的关键信息，实现了 `Identifiable` 和 `Equatable` 协议，方便在SwiftUI等框架中使用。
public struct CryoDownloadTask: Identifiable, Equatable {
    public static func == (lhs: CryoDownloadTask, rhs: CryoDownloadTask) -> Bool {
        lhs.id == rhs.id
    }
    /// 任务的唯一标识符。
    public let id: UUID
    /// 下载资源的URL。
    public let url: URL
    /// 文件保存的本地路径。
    public let destination: URL
    /// 下载完成后是否自动保存到相册。
    public let saveToAlbum: Bool
    /// 当前下载进度，范围从0.0到1.0。
    public var progress: Double
    /// 当前任务的状态。
    public var state: CryoDownloadState
    /// 关联的Alamofire下载请求对象。
    public var response: DownloadRequest?
    /// 附加参数（query/body参数，可选）。
    public let parameters: [String: Any]?
    /// 单任务自定义header（可选）。
    public let headers: HTTPHeaders?
}

// MARK: - 下载管理器事件委托
/// 下载管理器的事件委托协议。
///
/// 通过实现本协议，可以订阅下载任务和整体的各种状态变更事件，便于UI或业务层响应。
public protocol CryoDownloadManagerDelegate: AnyObject {
    /// 单任务状态或进度更新
    ///
    /// - Parameter task: 最新的任务信息
    func downloadDidUpdate(task: CryoDownloadTask)
    /// 所有未完成任务更新时回调
    ///
    /// - Parameter tasks: 当前所有未完成任务(非 completed/cancelled)
    func downloadManagerDidUpdateActiveTasks(_ tasks: [CryoDownloadTask])
    /// 已完成任务更新时回调
    ///
    /// - Parameter tasks: 当前所有已完成任务
    func downloadManagerDidUpdateCompletedTasks(_ tasks: [CryoDownloadTask])
    
    /// 已失败任务更新时回调
    ///
    /// - Parameter tasks: 当前所有已失败任务
    func downloadManagerDidUpdateFailureTasks(_ tasks: [CryoDownloadTask])
    
    /// 已取消任务更新时回调
    ///
    /// - Parameter tasks: 当前所有已取消任务
    func downloadManagerDidUpdateCancelTasks(_ tasks: [CryoDownloadTask])
    
    /// 整体进度或批量状态更新时回调
    ///
    /// - Parameters:
    ///   - overallProgress: 总体进度(0.0-1.0)
    ///   - batchState: 批量下载状态
    func downloadManagerDidUpdateProgress(overallProgress: Double, batchState: CryoDownloadBatchState)
}
public extension CryoDownloadManagerDelegate {
    func downloadDidUpdate(task: CryoDownloadTask) {}
    func downloadManagerDidUpdateActiveTasks(_ tasks: [CryoDownloadTask]) {}
    func downloadManagerDidUpdateCompletedTasks(_ tasks: [CryoDownloadTask]) {}
    func downloadManagerDidUpdateProgress(overallProgress: Double, batchState: CryoDownloadBatchState) {}
    func downloadManagerDidUpdateFailureTasks(_ tasks: [CryoDownloadTask]){}
    func downloadManagerDidUpdateCancelTasks(_ tasks: [CryoDownloadTask]){}
}

// MARK: - 批量/单任务下载管理器
/// 下载管理器，支持批量/单个下载、并发控制、进度与状态推送，支持额外参数与自定义header。
///
/// 支持最大并发数设置，自动排队。
/// 支持批量/单个暂停、恢复、取消、移除，并自动删除本地文件。
/// 线程安全，基于 actor 实现。
///
/// - Parameters:
///   - identifier: 队列唯一ID，默认自动生成
///   - baseURL: 下载基础URL（可选），如传入则addTask和批量任务可用相对路径
///   - maxConcurrentDownloads: 最大并发数，默认3
///   - headers: 全局请求头
///   - interceptor: 业务拦截器
///
/// ### 使用示例：
/// ```swift
/// let manager = CryoDownloadManager(baseURL: URL(string: "https://files.example.com"))
/// await manager.addDelegate(self)
/// let id1 = manager.addTask(pathOrURL: "/video/1.mp4", parameters: ["token": "abc"], headers: ["X-Auth": "token"])
/// let ids = manager.batchAddTasks(pathsOrURLs: ["/a.png", "/b.png"], parameters: ["userId":123])
/// await manager.batchStart(ids: ids)
/// ```
///
/// - Note: 推荐仅在主UI层持有DownloadManager实例，避免多实例并发下载同一文件。
/// - SeeAlso: ``CryoDownloadManagerDelegate``
public actor CryoDownloadManager {
    public let identifier: String
    /// 下载基础URL。支持传相对路径给下载任务。
    private let baseURL: URL?
    private var tasks: [UUID: CryoDownloadTask] = [:]
    private var delegates: NSHashTable<AnyObject> = NSHashTable.weakObjects()
    private var maxConcurrentDownloads: Int
    private let session: Session
    private let logging: CryoLogConfiguration
    /// 暂停只释放名额，取消或完成才移除请求批次。
    private var running = Set<UUID>()
    private var attempts: [UUID: UUID] = [:]
    private var pendingQueue: [UUID] = []
    private var lastBatchState: CryoDownloadBatchState = .idle
    private var overallCompletedCalled: Bool = false
    private let globalHeaders: HTTPHeaders?
    private let interceptor: CryoRequestIntercepting?
    private let tokenManager: CryoTokenManaging?
    /// 每个下载任务首次适配时捕获的认证会话上下文。
    private var authenticationContexts: [UUID: RequestAuthenticationContext] = [:]
    
    // MARK: - 闭包回调属性
    /// 单任务状态或进度更新回调
    private var onDownloadDidUpdate: ((CryoDownloadTask) -> Void)?
    /// 活跃任务列表更新回调
    private var onActiveTasksUpdate: (([CryoDownloadTask]) -> Void)?
    /// 已完成任务列表更新回调
    private var onCompletedTasksUpdate: (([CryoDownloadTask]) -> Void)?
    /// 总体进度与状态更新回调
    private var onProgressUpdate: ((Double, CryoDownloadBatchState) -> Void)?
    /// 已失败任务列表更新回调
    private var onFailedTasksUpdate: (([CryoDownloadTask]) -> Void)?
    /// 已取消任务列表更新回调
    private var onCancelTasksUpdate: (([CryoDownloadTask]) -> Void)?
    
    /// 创建下载管理器
    ///
    /// - Parameters:
    ///   - identifier: 队列唯一ID，默认自动生成
    ///   - baseURL: 下载基础URL（可选），如传入则addTask和批量任务可用相对路径
    ///   - maxConcurrentDownloads: 最大并发数，默认3
    ///   - headers: 全局请求头
    ///   - interceptor: 业务拦截器
    ///   - session: 请求会话，建议与 CryoRequest 配置共用。
    ///   - logging: 调试日志配置，DEBUG 默认详细输出，Release 不输出。
    ///   - tokenManager: Token 管理
    ///
    /// - Note:
    ///   - ``CryoRequestIntercepting`` 与 ``CryoTokenManaging`` 需要搭配一起使用.
    ///   - 当``CryoRequestIntercepting``为请求注入token时,会默认从传入的``CryoTokenManaging``进行读取
    public init(
        identifier: String = UUID().uuidString,
        baseURL: URL? = nil,
        maxConcurrentDownloads: Int = 3,
        headers: HTTPHeaders? = nil,
        interceptor: CryoRequestIntercepting? = nil,
        tokenManager: CryoTokenManaging? = nil,
        session: Session = .default,
        logging: CryoLogConfiguration = .init()
    ) {
        self.session = session
        self.logging = logging
        self.identifier = identifier
        self.baseURL = baseURL
        self.maxConcurrentDownloads = max(1, maxConcurrentDownloads)
        self.globalHeaders = headers
        self.interceptor = interceptor
        self.tokenManager = tokenManager
    }
    
    // MARK: - URL拼接辅助
    /// 将相对路径或完整URL转换为绝对URL
    ///
    /// - Parameter pathOrURL: 路径或完整URL
    /// - Returns: 绝对URL
    private func makeAbsoluteURL(from pathOrURL: String) -> URL? {
        if let url = URL(string: pathOrURL), url.scheme != nil {
            return url
        } else if let baseURL, let url = URL(string: pathOrURL, relativeTo: baseURL) {
            return url.absoluteURL
        } else {
            return nil
        }
    }
    
    // MARK: - 事件委托注册
    public func addDelegate(_ delegate: CryoDownloadManagerDelegate) {
        delegates.add(delegate)
    }
    public func removeDelegate(_ delegate: CryoDownloadManagerDelegate) {
        delegates.remove(delegate)
    }
    
    // MARK: - 任务注册与调度
    
    /// 注册单个任务（支持参数/headers）
    ///
    /// - Parameters:
    ///   - pathOrURL: 下载资源的相对路径或完整URL
    ///   - destination: 保存路径(可选)
    ///   - saveToAlbum: 是否自动保存到相册
    ///   - parameters: 附加参数（query/body参数，可选）
    ///   - headers: 单任务自定义header（可选）
    /// - Returns: 任务ID
    public func addTask(
        pathOrURL: String,
        destination: URL? = nil,
        saveToAlbum: Bool = false,
        parameters: [String: Any]? = nil,
        headers: HTTPHeaders? = nil
    ) -> UUID {
        let id = UUID()
        guard let url = makeAbsoluteURL(from: pathOrURL) else {
            let failedURL = URL(string: "about:blank")!
            let fallbackName = UUID().uuidString
            let destURL = destination ?? Self.defaultDownloadFolder().appendingPathComponent(fallbackName)
            let task = CryoDownloadTask(
                id: id,
                url: failedURL,
                destination: destURL,
                saveToAlbum: saveToAlbum,
                progress: 0,
                state: .failed,
                response: nil,
                parameters: parameters,
                headers: headers
            )
            tasks[id] = task
            notifyTaskListUpdate()
            notifyProgressAndBatchState()
            return id
        }
        let destURL = destination ?? Self.defaultDownloadFolder().appendingPathComponent(url.lastPathComponent)
        let task = CryoDownloadTask(
            id: id,
            url: url,
            destination: destURL,
            saveToAlbum: saveToAlbum,
            progress: 0,
            state: .idle,
            response: nil,
            parameters: parameters,
            headers: headers
        )
        tasks[id] = task
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        return id
    }
    
    /// 批量注册任务（支持参数/headers）
    ///
    /// - Parameters:
    ///   - pathsOrURLs: 路径/URL字符串数组
    ///   - destinationFolder: 保存目录(可选)
    ///   - saveToAlbum: 是否自动保存到相册
    ///   - parameters: 附加参数（query/body参数，可选）
    ///   - headers: 单任务自定义header（可选）
    /// - Returns: 任务ID数组
    public func batchAddTasks(
        pathsOrURLs: [String],
        destinationFolder: URL? = nil,
        saveToAlbum: Bool = false,
        parameters: [String: Any]? = nil,
        headers: HTTPHeaders? = nil
    ) -> [UUID] {
        var ids: [UUID] = []
        for pathOrURL in pathsOrURLs {
            let id = addTask(
                pathOrURL: pathOrURL,
                destination: destinationFolder?.appendingPathComponent((URL(string: pathOrURL)?.lastPathComponent) ?? (pathOrURL as NSString).lastPathComponent),
                saveToAlbum: saveToAlbum,
                parameters: parameters,
                headers: headers
            )
            ids.append(id)
        }
        return ids
    }
    
    /// 启动单任务（注册并立即下载），支持参数/headers
    ///
    /// - Parameters:
    ///   - pathOrURL: 下载资源的相对路径或完整URL
    ///   - destination: 保存路径(可选)
    ///   - saveToAlbum: 是否自动保存到相册
    ///   - parameters: 附加参数（query/body参数，可选）
    ///   - headers: 单任务自定义header（可选）
    /// - Returns: 任务ID
    public func startDownload(
        pathOrURL: String,
        destination: URL? = nil,
        saveToAlbum: Bool = false,
        parameters: [String: Any]? = nil,
        headers: HTTPHeaders? = nil
    ) async -> UUID {
        let id = addTask(
            pathOrURL: pathOrURL,
            destination: destination,
            saveToAlbum: saveToAlbum,
            parameters: parameters,
            headers: headers
        )
        enqueueOrStartTask(id: id)
        updateBatchStateIfNeeded()
        return id
    }
    
    /// 批量注册并立即启动下载任务，支持参数/headers
    ///
    /// - Parameters:
    ///   - pathsOrURLs: 路径/URL字符串数组
    ///   - destinationFolder: 保存目录(可选)
    ///   - saveToAlbum: 是否自动保存到相册
    ///   - parameters: 附加参数（query/body参数，可选）
    ///   - headers: 单任务自定义header（可选）
    /// - Returns: 任务ID数组
    public func batchDownload(
        pathsOrURLs: [String],
        destinationFolder: URL? = nil,
        saveToAlbum: Bool = false,
        parameters: [String: Any]? = nil,
        headers: HTTPHeaders? = nil
    ) async -> [UUID] {
        var ids: [UUID] = []
        for pathOrURL in pathsOrURLs {
            let id = await startDownload(
                pathOrURL: pathOrURL,
                destination: destinationFolder?.appendingPathComponent((URL(string: pathOrURL)?.lastPathComponent) ?? (pathOrURL as NSString).lastPathComponent),
                saveToAlbum: saveToAlbum,
                parameters: parameters,
                headers: headers
            )
            ids.append(id)
        }
        return ids
    }
    
    /// 启动所有任务（idle/paused）
    public func startAllTasks() {
        self.batchStart(ids: allTaskIDs())
    }
    /// 暂停所有任务
    public func stopAllTasks() {
        self.batchPause(ids: allTaskIDs())
    }
    
    /// 取消全部任务（可以重新启动/恢复）
    ///
    /// - Parameter shouldDeleteFile: 是否同时删除已下载文件,默认不删除
    public func cancelAllTasks(shouldDeleteFile: Bool = false) {
        let ids = allTaskIDs()
        for id in ids {
            cancelTask(id: id, shouldDeleteFile: shouldDeleteFile)
        }
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        updateBatchStateIfNeeded()
    }

    /// 删除全部任务（彻底删除，无法恢复/重新启动）
    ///
    /// - Parameter shouldDeleteFile: 是否同时删除已下载文件,默认删除
    public func removeAllTasks(shouldDeleteFile: Bool = true) {
        let ids = allTaskIDs()
        for id in ids {
            cancelTask(id: id, shouldDeleteFile: shouldDeleteFile)
            tasks[id] = nil
        }
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        updateBatchStateIfNeeded()
    }
    
    /// 批量启动任务
    ///
    /// - Parameter ids: 需要启动的任务ID数组
    public func batchStart(ids: [UUID]) {
        for id in ids {
            if let task = tasks[id], task.state == .idle || task.state == .paused || task.state == .cancelled || task.state == .failed{
                enqueueOrStartTask(id: id)
            }
        }
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        updateBatchStateIfNeeded()
    }
    /// 批量恢复任务（等价于批量启动）
    ///
    /// - Parameter ids: 需要恢复的任务ID数组
    public func batchResume(ids: [UUID]) {
        batchStart(ids: ids)
    }
    /// 批量暂停任务
    ///
    /// - Parameter ids: 需要暂停的任务ID数组
    public func batchPause(ids: [UUID]) {
        for id in ids { pauseTask(id: id) }
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        updateBatchStateIfNeeded()
    }
    /// 批量取消任务
    ///
    /// - Parameters:
    ///   - ids: 需要取消的任务ID数组
    ///   - shouldDeleteFile: 是否删除本地文件（默认不删除）
    public func batchCancel(ids: [UUID], shouldDeleteFile: Bool = false) {
        for id in ids { cancelTask(id: id, shouldDeleteFile: shouldDeleteFile) }
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        updateBatchStateIfNeeded()
    }
    /// 批量移除任务
    ///
    /// - Parameters:
    ///   - ids: 需要移除的任务ID数组
    ///   - shouldDeleteFile: 是否删除本地文件（默认删除）
    public func batchRemove(ids: [UUID], shouldDeleteFile: Bool = true) {
        for id in ids { removeTask(id: id, shouldDeleteFile: shouldDeleteFile) }
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        updateBatchStateIfNeeded()
    }
    /// 设置最大并发下载数
    ///
    /// - Parameter count: 新的并发数，最小1
    public func setMaxConcurrentDownloads(_ count: Int) {
        self.maxConcurrentDownloads = max(1, count)
        Task { self.checkAndStartNext() }
    }
    
    // MARK: - 单任务控制
    public func startTask(id: UUID) {
        enqueueOrStartTask(id: id)
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        updateBatchStateIfNeeded()
    }
    public func pauseTask(id: UUID) {
        guard var task = tasks[id], task.state == .downloading || pendingQueue.contains(id) else { return }
        pendingQueue.removeAll { $0 == id }
        task.response?.suspend()
        running.remove(id)
        task.state = .paused
        tasks[id] = task
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        Task { self.checkAndStartNext() }
    }
    /// 暂停时复用底层请求，取消或失败后从头发起新请求。
    public func resumeTask(id: UUID) {
        guard let task = tasks[id] else {return}
        if task.state == .paused || task.state == .idle || task.state == .failed || task.state == .cancelled{
            enqueueOrStartTask(id: id)
            notifyTaskListUpdate()
            notifyProgressAndBatchState()
            updateBatchStateIfNeeded()
        }
    }
    public func cancelTask(id: UUID, shouldDeleteFile: Bool = false) {
        guard var task = tasks[id] else { return }
        pendingQueue.removeAll { $0 == id }
        attempts[id] = nil
        authenticationContexts[id] = nil
        task.response?.cancel()
        task.response = nil
        if running.remove(id) != nil { Task { self.checkAndStartNext() } }
        if shouldDeleteFile, FileManager.default.fileExists(atPath: task.destination.path) {
            try? FileManager.default.removeItem(at: task.destination)
        }
        task.state = .cancelled
        tasks[id] = task
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        updateBatchStateIfNeeded()
    }
    public func removeTask(id: UUID, shouldDeleteFile: Bool = true) {
        cancelTask(id: id, shouldDeleteFile: shouldDeleteFile)
        tasks[id] = nil
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        updateBatchStateIfNeeded()
    }
    
    // MARK: - 私有：任务调度与下载
    /// 将任务加入队列或立即启动。参数/headers会应用到实际请求。
    private func enqueueOrStartTask(id: UUID) {
        guard var task = tasks[id] else { return }
        guard [.idle, .paused, .failed, .cancelled].contains(task.state),
              task.url.scheme != "about" else { return }
        if task.state == .failed || task.state == .cancelled {
            task.progress = 0
            task.response = nil
            task.state = .idle
            tasks[id] = task
        }
        if running.count < maxConcurrentDownloads {
            startTaskInternal(id: id)
        } else {
            if !pendingQueue.contains(id) {
                pendingQueue.append(id)
            }
            task.state = .idle
            tasks[id] = task
        }
    }
    
    /// 内部启动任务，支持参数/headers
    private func startTaskInternal(id: UUID) {
        guard var currentTask = tasks[id] else { return }
        guard currentTask.state == .idle || currentTask.state == .paused else { return }
        pendingQueue.removeAll { $0 == id }
        running.insert(id)
        currentTask.state = .downloading
        tasks[id] = currentTask
        if let existing = currentTask.response, attempts[id] != nil {
            existing.resume()
            return
        }
        let attempt = UUID()
        attempts[id] = attempt
        let destinationURL = currentTask.destination.deletingLastPathComponent()
            .appendingPathComponent(".cryo-" + attempt.uuidString)
        let started = ProcessInfo.processInfo.systemUptime
        let destination: DownloadRequest.Destination = { _, _ in
            (destinationURL, [.createIntermediateDirectories, .removePreviousFile])
        }
        
        // 合并全局header和任务header
        var mergedHeaders = globalHeaders ?? HTTPHeaders()
        if let headers = currentTask.headers {
            for h in headers { mergedHeaders.update(name: h.name, value: h.value) }
        }
        
        // 支持参数（自动拼接query，或可扩展为POST/body方式）
        let method: HTTPMethod = .get // 如需post/put可扩展参数
        let urlRequestConvertible: URLConvertible
        if method == .get, let parameters = currentTask.parameters, !parameters.isEmpty {
            var components = URLComponents(url: currentTask.url, resolvingAgainstBaseURL: false)
            let queryItems: [URLQueryItem] = parameters.map { (k,v) in URLQueryItem(name: k, value: "\(v)") }
            let existing = components?.queryItems ?? []
            components?.queryItems = existing + queryItems
            urlRequestConvertible = components?.url ?? currentTask.url
        } else {
            urlRequestConvertible = currentTask.url
        }
        
        let authenticationSession =
            (interceptor as? CryoAuthenticationSessionProviding)?.authenticationSession
        let authenticationContext = authenticationSession == nil
            ? nil
            : RequestAuthenticationContext()
        if let authenticationContext {
            authenticationContexts[id] = authenticationContext
        }
        let interceptorAdapter = InterceptorAdapter(
            interceptor: interceptor,
            tokenManager: tokenManager,
            authenticationSession: authenticationSession,
            authenticationContext: authenticationContext
        )

        let request = session.download(
            urlRequestConvertible,
            method: method,
            headers: mergedHeaders,
            interceptor: interceptorAdapter,
            to: destination
        )
            .validate(statusCode: 200..<300)
            .downloadProgress { [weak self] progress in
                Task { await self?.onProgress(id: id, attempt: attempt, progress: progress.fractionCompleted) }
            }
            .responseURL { [weak self] response in
                guard let self else {
                    try? FileManager.default.removeItem(at: destinationURL)
                    return
                }
                Task { await self.onComplete(id: id, attempt: attempt, response: response, staging: destinationURL, started: started) }
            }
        if !session.startRequestsImmediately { request.resume() }
        currentTask.response = request
        tasks[id] = currentTask
    }
    
    /// 检查等待队列，尝试启动下一个任务
    private func checkAndStartNext() {
        while running.count < maxConcurrentDownloads, !pendingQueue.isEmpty {
            let nextId = pendingQueue.removeFirst()
            if let task = tasks[nextId], task.state == .idle {
                startTaskInternal(id: nextId)
            }
        }
        notifyProgressAndBatchState()
    }
    
    // MARK: - 下载事件处理
    private func onProgress(id: UUID, attempt: UUID, progress: Double) {
        guard attempts[id] == attempt, var currentTask = tasks[id] else { return }
        currentTask.progress = progress
        if currentTask.state == .downloading {
            tasks[id] = currentTask
            notifyTaskListUpdate()
            notifyProgressAndBatchState()
            notifySingleTaskUpdate(currentTask)
        }
    }
    private func onComplete(id: UUID, attempt: UUID, response: AFDownloadResponse<URL>,
                            staging: URL, started: TimeInterval) async {
        let files = FileManager.default
        defer { try? files.removeItem(at: staging) }
        guard attempts[id] == attempt, var task = tasks[id] else { return }
        attempts[id] = nil
        running.remove(id)
        pendingQueue.removeAll { $0 == id }
        let context = authenticationContexts.removeValue(forKey: id)
        do {
            let file = try response.result.get()
            if files.fileExists(atPath: task.destination.path) {
                _ = try files.replaceItemAt(task.destination, withItemAt: file)
            } else {
                try files.moveItem(at: file, to: task.destination)
            }
            task.progress = 1
            task.state = .completed
            if let request = task.response { logging.write(request, started: started) }
        } catch {
            let cancelled = response.error?.isExplicitlyCancelledError == true ||
                (response.error?.underlyingError as? URLError)?.code == .cancelled
            task.state = cancelled ? .cancelled : .failed
            var body: Data?
            // 错误正文最多读取 64 KiB，成功的文件不读入内存。
            if let code = response.response?.statusCode, !(200..<300).contains(code),
               let handle = try? FileHandle(forReadingFrom: staging) {
                defer { try? handle.close() }
                body = try? handle.read(upToCount: 65536)
            }
            if let request = task.response, !cancelled {
                logging.write(request, started: started, data: body,
                              failure: .wrapping(error, response: response.response, responseData: body))
            }
            notifyGlobalFailure(error: error, response: response.response, responseData: body,
                                request: response.request, context: context,
                                preferredKind: cancelled ? .cancelled : nil)
        }
        tasks[id] = task
        notifyTaskListUpdate()
        notifySingleTaskUpdate(task)
        checkAndStartNext()
        #if canImport(Photos)
        if task.state == .completed && task.saveToAlbum {
            await Self.saveToAlbumIfNeeded(fileURL: task.destination)
        }
        #endif
    }

    /// 推送单任务更新事件
    private func notifySingleTaskUpdate(_ task: CryoDownloadTask) {
        for delegate in delegates.allObjects {
            Task { @MainActor in
                (delegate as? CryoDownloadManagerDelegate)?.downloadDidUpdate(task: task)
            }
        }
        if let handler = onDownloadDidUpdate {
            Task { await MainActor.run { handler(task) } }
        }
    }

    /// 将下载失败发送到当前拦截器的统一全局处理入口。
    /// - Parameters:
    ///   - error: 下载产生的原始错误。
    ///   - response: HTTP 响应。
    ///   - responseData: 下载响应数据。
    ///   - request: 发生失败的 URL 请求。
    ///   - context: 请求首次适配的认证版本与最终失效处理结果。
    ///   - preferredKind: 上层已确定的错误类别。
    private func notifyGlobalFailure(
        error: Error,
        response: HTTPURLResponse?,
        responseData: Data?,
        request: URLRequest?,
        context: RequestAuthenticationContext?,
        preferredKind: CryoFailure.Kind? = nil
    ) {
        guard let handler = interceptor as? CryoFailureHandling else { return }
        let failure = CryoFailure.wrapping(
            error,
            response: response,
            responseData: responseData,
            authenticationRevision: context?.revision,
            preferredKind: preferredKind
        )
        let recorded = preferredKind == nil ? context?.recordedHTTPFailure(status: failure.statusCode) : nil
        if recorded?.consumed != true {
            handler.handleFailure(recorded?.failure ?? failure, request: request)
        }
    }
    
    // MARK: - 事件派发
    private func notifyTaskListUpdate() {
//        _ = allTaskInfos()
        let active = activeTasks()
        let completed = completedTasks()
        let failedTasks = failedTasks()
        let cancelTasks = cancelledTasks()

        for delegate in delegates.allObjects {
            Task { @MainActor in
                (delegate as? CryoDownloadManagerDelegate)?.downloadManagerDidUpdateActiveTasks(active)
                (delegate as? CryoDownloadManagerDelegate)?.downloadManagerDidUpdateCompletedTasks(completed)
                (delegate as? CryoDownloadManagerDelegate)?.downloadManagerDidUpdateCancelTasks(cancelTasks)
                (delegate as? CryoDownloadManagerDelegate)?.downloadManagerDidUpdateFailureTasks(failedTasks)
            }
        }
        if let handler = onActiveTasksUpdate {
            Task { await MainActor.run { handler(active) } }
        }
        if let handler = onCompletedTasksUpdate {
            Task { await MainActor.run { handler(completed) } }
        }
        if let handler = onFailedTasksUpdate {
            Task { await MainActor.run { handler(failedTasks) } }
        }
        if let handler = onCancelTasksUpdate {
            Task { await MainActor.run { handler(cancelTasks) } }
        }
    }
    private func notifyProgressAndBatchState() {
        let progress = calcOverallProgress()
        let batch = calcBatchState()
        for delegate in delegates.allObjects {
            Task { @MainActor in
                (delegate as? CryoDownloadManagerDelegate)?.downloadManagerDidUpdateProgress(overallProgress: progress, batchState: batch)
            }
        }
        if let handler = onProgressUpdate {
            Task { await MainActor.run { handler(progress,batch) } }
        }
        if isOverallCompleted(), !overallCompletedCalled {
            overallCompletedCalled = true
        } else if !isOverallCompleted() && overallCompletedCalled {
            overallCompletedCalled = false
        }
    }
    private func updateBatchStateIfNeeded() {
        let newState = calcBatchState()
        if newState != lastBatchState {
            lastBatchState = newState
            notifyProgressAndBatchState()
        }
    }
    
    // MARK: - 状态/查询接口
    /// 获取所有任务信息
    public func allTaskInfos() -> [CryoDownloadTask] {
        return Array(tasks.values)
    }
    /// 获取所有任务ID
    public func allTaskIDs() -> [UUID] {
        return Array(tasks.keys)
    }
    /// 获取单个任务信息
    public func getTaskInfo(id: UUID) -> CryoDownloadTask? {
        return tasks[id]
    }
    
    /// 获取所有已完成任务
    public func completedTasks() -> [CryoDownloadTask] {
        tasks.values.filter { $0.state == .completed }
    }
    /// 获取所有未完成任务（非 completed/cancelled）
    public func activeTasks() -> [CryoDownloadTask] {
        tasks.values.filter { $0.state != .completed && $0.state != .cancelled }
    }
    /// 获取所有已失败任务
    public func failedTasks() -> [CryoDownloadTask] {
        tasks.values.filter { $0.state == .failed }
    }
    /// 获取所有已取消任务
    public func cancelledTasks() -> [CryoDownloadTask] {
        tasks.values.filter { $0.state == .cancelled }
    }
    
    // MARK: - 进度/批量状态计算
    private func calcOverallProgress() -> Double {
        let validTasks = tasks.values.filter { $0.state != .cancelled }
        guard !validTasks.isEmpty else { return 1.0 }
        let sum = validTasks.map { min($0.progress, 1.0) }.reduce(0, +)
        return sum / Double(validTasks.count)
    }
    private func isOverallCompleted() -> Bool {
        let validTasks = tasks.values.filter { $0.state != .cancelled }
        return !validTasks.isEmpty && validTasks.allSatisfy { $0.state == .completed }
    }
    private func calcBatchState() -> CryoDownloadBatchState {
        let validTasks = tasks.values.filter { $0.state != .cancelled }
        if validTasks.isEmpty { return .idle }
        if validTasks.allSatisfy({ $0.state == .completed }) { return .completed }
        if validTasks.allSatisfy({ $0.state == .paused }) { return .paused }
        if validTasks.contains(where: { $0.state == .downloading }) { return .downloading }
        return .idle
    }
    
    // MARK: - 文件管理辅助
    private static func defaultDownloadFolder() -> URL {
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let downloadsFolder = documentsPath.appendingPathComponent("Downloads")
        if !FileManager.default.fileExists(atPath: downloadsFolder.path) {
            try? FileManager.default.createDirectory(at: downloadsFolder, withIntermediateDirectories: true, attributes: nil)
        }
        return downloadsFolder
    }
    
    #if canImport(Photos)
    private static func saveToAlbumIfNeeded(fileURL: URL) async {
        let category = mimeTypeForURL(fileURL).category
        guard category == .image || category == .video else { return }
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch status {
        case .authorized:
            performSaveToAlbum(fileURL: fileURL, isVideo: category == .video)
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { newStatus in
                if newStatus == .authorized {
                    performSaveToAlbum(fileURL: fileURL, isVideo: category == .video)
                }
            }
        default:
            break
        }
    }
    private static func performSaveToAlbum(fileURL: URL, isVideo: Bool) {
        PHPhotoLibrary.shared().performChanges {
            if isVideo {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            } else {
                PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: fileURL)
            }
        } completionHandler: { _, _ in }
    }
#endif

    // MARK: - 链式闭包回调注册
    /// 单任务状态或进度更新回调
    ///
    /// - Parameter handler: 回调闭包，参数为最新的任务信息
    /// - Returns: Self，便于链式调用
    @discardableResult
    public func onDownloadDidUpdate(_ handler: @escaping (CryoDownloadTask) -> Void) -> Self {
        self.onDownloadDidUpdate = handler
        return self
    }
    /// 所有未完成任务更新时回调
    ///
    /// - Parameter handler: 回调闭包，参数为当前所有未完成任务
    /// - Returns: Self，便于链式调用
    @discardableResult
    public func onActiveTasksUpdate(_ handler: @escaping ([CryoDownloadTask]) -> Void) -> Self {
        self.onActiveTasksUpdate = handler
        return self
    }
    /// 已完成任务更新时回调
    ///
    /// - Parameter handler: 回调闭包，参数为当前所有已完成任务
    /// - Returns: Self，便于链式调用
    @discardableResult
    public func onCompletedTasksUpdate(_ handler: @escaping ([CryoDownloadTask]) -> Void) -> Self {
        self.onCompletedTasksUpdate = handler
        return self
    }
    /// 所有已取消任务更新时回调
    ///
    /// - Parameter handler: 回调闭包，参数为当前所有已取消任务
    /// - Returns: Self，便于链式调用
    @discardableResult
    public func onCancelTasksUpdate(_ handler: @escaping ([CryoDownloadTask]) -> Void) -> Self {
        self.onCancelTasksUpdate = handler
        return self
    }
    /// 所有已失败任务更新时回调
    ///
    /// - Parameter handler: 回调闭包，参数为当前所有已失败任务
    /// - Returns: Self，便于链式调用
    @discardableResult
    public func onFailedTasksUpdate(_ handler: @escaping ([CryoDownloadTask]) -> Void) -> Self {
        self.onFailedTasksUpdate = handler
        return self
    }
    /// 整体进度或批量状态更新时回调
    ///
    /// - Parameter handler: 回调闭包，参数为总体进度(0.0-1.0)和批量下载状态
    /// - Returns: Self，便于链式调用
    @discardableResult
    public func onProgressUpdate(_ handler: @escaping (Double, CryoDownloadBatchState) -> Void) -> Self {
        self.onProgressUpdate = handler
        return self
    }
}
