import Foundation
import Alamofire
import SwiftyJSON

// MARK: - 上传文件来源
/// 上传文件来源（支持本地URL或内存二进制数据）
///
/// - fileURL: 本地文件路径
/// - fileData: 内存二进制数据
public enum CryoUploadFileSource {
    /// 本地文件路径
    case fileURL(URL)
    /// 内存二进制数据
    case fileData(Data)
}

// MARK: - 上传文件项
/// 上传任务中的单个文件描述，支持本地文件和内存数据。
///
/// - file: 文件来源（URL或Data）
/// - name: 此文件对应的表单字段名
/// - fileName: 文件名（对于Data类型必填，URL类型默认lastPathComponent）
/// - mimeType: MIME类型（可选，建议Data类型传）
///
/// ### 使用示例
/// ```swift
/// let fileItem1 = CryoUploadFile(fileURL: someURL, name: "image")
/// let fileItem2 = CryoUploadFile(data: imageData, name: "image", fileName: "photo.png", mimeType: "image/png")
/// ```
public struct CryoUploadFile {
    public let file: CryoUploadFileSource
    public let name: String
    public let fileName: String?
    public let mimeType: String?
    
    /// 以本地文件初始化
    ///
    /// - Parameters:
    ///   - fileURL: 本地文件URL
    ///   - name: 表单字段名，默认"file"
    ///   - fileName: 文件名，默认取URL最后一段
    ///   - mimeType: MIME类型
    public init(fileURL: URL, name: String = "file", fileName: String? = nil, mimeType: String? = nil) {
        self.file = .fileURL(fileURL)
        self.name = name
        self.fileName = fileName
        self.mimeType = mimeType
    }
    
    /// 以内存二进制数据初始化
    ///
    /// - Parameters:
    ///   - data: 文件二进制数据
    ///   - name: 表单字段名，默认"file"
    ///   - fileName: 文件名（必填）
    ///   - mimeType: MIME类型
    public init(data: Data, name: String = "file", fileName: String, mimeType: String? = nil) {
        self.file = .fileData(data)
        self.name = name
        self.fileName = fileName
        self.mimeType = mimeType
    }
}

// MARK: - 上传状态
/// 上传任务状态枚举
///
/// - idle: 任务处于等待状态
/// - uploading: 任务正在上传
/// - paused: 任务已暂停
/// - completed: 任务已完成
/// - failed: 任务失败
/// - cancelled: 任务已取消
public enum CryoUploadState: String {
    /// 任务处于等待状态
    case idle
    /// 任务正在上传
    case uploading
    /// 任务已暂停
    case paused
    /// 任务已完成
    case completed
    /// 任务失败
    case failed
    /// 任务已取消
    case cancelled
}

// MARK: - 批量上传整体状态
/// 批量上传状态（用于整体进度与控制）
///
/// - idle: 所有任务都未开始或无任务
/// - uploading: 至少有一个任务正在上传
/// - paused: 所有任务都已暂停
/// - completed: 所有任务都已完成
public enum CryoUploadBatchState: String {
    /// 所有任务都未开始或无任务
    case idle
    /// 至少有一个任务正在上传
    case uploading
    /// 所有任务都已暂停
    case paused
    /// 所有任务都已完成
    case completed
}

// MARK: - 上传任务泛型结构体
/// 泛型上传任务结构体
///
/// 用于描述一个上传任务的详细信息，支持与后端返回的泛型模型类型自动关联。
///
/// - Model: 响应模型类型，需遵循 `CryoJSONParseable` 协议
///
/// ### 使用示例
/// ```swift
/// let task = CryoUploadTask<UploadModel>(id: UUID(), files: [item], progress: 0, state: .idle)
/// ```
public struct CryoUploadTask<Model: CryoJSONParseable>: Identifiable, Equatable {
    /// 任务唯一ID
    public let id: UUID
    /// 上传的文件项
    public let files: [CryoUploadFile]
    /// 上传进度 0~1
    public var progress: Double
    /// 当前任务状态
    public var state: CryoUploadState
    /// 关联的 Alamofire 请求对象
    public var response: DataRequest?
    /// 上传任务的 CryoResult 结果信息
    public var cryoResult: CryoResult?
    /// 上传后自动解析的响应数据模型
    public var model: Model?
    /// 判断两个任务是否同一任务（根据ID）
    public static func == (lhs: CryoUploadTask<Model>, rhs: CryoUploadTask<Model>) -> Bool { lhs.id == rhs.id }
}

// MARK: - 上传管理器（支持泛型模型，批量/单个任务管理）
/// 批量/单任务上传管理器（支持泛型模型响应）
///
/// 1. 支持本地文件和二进制内存数据上传；
/// 2. 支持全局和任务级别表单参数（全局参数可被任务参数覆盖）；
/// 3. 支持多文件合并为一个任务，文件和参数一同拼接到 multipart/form-data；
/// 4. 支持任务进度、队列/并发控制、暂停/恢复/取消/删除等操作；
/// 5. 泛型响应类型，自动解析响应为你的自定义模型；
///
/// - Note:
///   - 需要准确判断上传结果(成功或失败),必须传入自定义拦截器，且该拦截器继承自`CryoDefaultInterceptor`，并配置好响应数据结构（见下方示例）。
///   - 泛型`Model`必须实现`CryoJSONParseable`协议，见下方示例。
/// - SeeAlso: ``CryoUploadFile``, ``CryoUploadTask``
///
/// ### 配置拦截器和响应结构示例
/// ```swift
/// // 自定义拦截器，必须继承 CryoDefaultInterceptor
/// class UploadInterceptor: CryoDefaultInterceptor, @unchecked Sendable {
///     init(){
///         let responseConfig = UploadResponseConfig()
///         super.init(responseConfig: responseConfig)  // 配置响应结构
///     }
/// }
///
/// // 配置响应结构（支持深层数据）
/// final class UploadResponseConfig: CryoDefaultResponseConfiguration, @unchecked Sendable {
///     override func extractData(from json: JSON, originalData: Data) -> Result<Data, any Error> {
///         let targetData = json["data"]
///         if !targetData.exists() || targetData.type == .null { return .success(originalData) }
///         do {
///             let validData: Data = try targetData.rawData()
///             return .success(validData)
///         } catch {
///             return .failure(error)
///         }
///     }
///     override func extractFailureReason(from json: JSON, originalData: Data) -> String? {
///         json["success"].string
///     }
///     override func isSuccess(json: JSON) -> Bool {
///         return json["status"].intValue == 200
///     }
/// }
/// ```
///
/// ### 泛型响应模型示例
/// ```swift
/// class UploadModel: CryoJSONParseable {
///     var url_viewer: String = ""
///     var display_url: String = ""
///     let id = UUID()
///     required init?(json: JSON) {
///         url_viewer = json.string("url_viewer", defaultValue: "")
///         display_url = json.string("display_url", defaultValue: "")
///     }
/// }
/// ```
///
/// ### 使用示例
/// ```swift
/// let uploadManager = CryoUploadManager<UploadModel>(
///     uploadURL: URL(string: "https://api.imgbb.com/1/upload")!,
///     parameters: ["key": "xxx"],
///     maxConcurrentUploads: 3,
///     interceptor: UploadInterceptor()
/// )
///
/// let fileItem = CryoUploadFile(data: imageData, name: "image", fileName: "photo.jpg", mimeType: "image/jpeg")
/// let taskID = await uploadManager.addTask(files: [fileItem])
/// await uploadManager.startTask(id: taskID)
/// ```
///
public actor CryoUploadManager<Model: CryoJSONParseable> {
    // MARK: - 基本属性
    /// 队列唯一标识
    public let identifier: String
    /// 全局上传API接口URL
    public let uploadURL: URL
    /// 全局表单参数
    public let parameters: [String: Any]?
    /// 全局HTTP请求头
    public let headers: HTTPHeaders?
    /// 最大并发上传数
    public var maxConcurrentUploads: Int = 0

    // 任务存储
    internal var tasks: [UUID: CryoUploadTask<Model>] = [:]
    private let session: Session
    private let logging: CryoLogConfiguration
    /// 暂停只释放名额，取消或完成才移除请求批次。
    private var running = Set<UUID>()
    private var attempts: [UUID: UUID] = [:]
    internal var pendingQueue: [UUID] = []
    internal var lastBatchState: CryoUploadBatchState = .idle

    /// 业务拦截器（必须继承 CryoDefaultInterceptor）
    internal var interceptor: CryoDefaultInterceptor
    /// Token 管理
    internal var tokenManager: CryoTokenManaging
    // MARK: - 链式闭包事件属性
    /// 单任务状态更新回调（每当某个上传任务变化时触发）
    private var _onUploadDidUpdate: ((CryoUploadTask<Model>) -> Void)?
    /// 批量总体进度或批量状态更新回调（如所有任务进度、整体状态变化时触发）
    private var _onProgressUpdate: ((Double, CryoUploadBatchState) -> Void)?
    /// 所有任务列表变化回调（任务有增删或状态变更时触发，含全部状态）
    private var _onTasksUpdate: (([CryoUploadTask<Model>]) -> Void)?
    /// 未完成任务列表变化回调（上传中、等待、暂停、失败等非完成状态变化时触发）
    private var _onActiveTasksUpdate: (([CryoUploadTask<Model>]) -> Void)?
    /// 已完成任务列表变化回调（完成任务变化时触发）
    private var _onCompletedTasksUpdate: (([CryoUploadTask<Model>]) -> Void)?
    /// 失败任务列表变化回调（任务失败相关变化时触发）
    private var _onFailureTasksUpdated: (([CryoUploadTask<Model>]) -> Void)?
    
    
    /// 初始化方法（必填上传URL、拦截器，其它参数可选）
    /// - Parameters:
    ///   - identifier: 队列唯一ID，默认自动生成
    ///   - uploadURL: 上传API接口URL
    ///   - parameters: 全局表单参数
    ///   - headers: 全局HTTP请求头
    ///   - maxConcurrentUploads: 最大并发上传数
    ///   - interceptor: 必须继承自DefaultInterceptor
    ///   - session: 请求会话，建议与 CryoRequest 配置共用。
    ///   - logging: 调试日志配置，DEBUG 默认详细输出，Release 不输出。
    ///   - tokenManager: Token管理器，默认DefaultTokenManager
    ///
    /// - Note: 必须正确配置 interceptor 和 Model 泛型。
    public init(
        identifier: String = UUID().uuidString,
        uploadURL: URL,
        parameters: [String: Any]? = nil,
        headers: HTTPHeaders? = nil,
        maxConcurrentUploads: Int = 3,
        interceptor: CryoDefaultInterceptor,
        tokenManager: CryoTokenManaging = CryoDefaultTokenManager(),
        session: Session = .default,
        logging: CryoLogConfiguration = .init()
    ) {
        self.session = session
        self.logging = logging
        self.identifier = identifier
        self.uploadURL = uploadURL
        self.parameters = parameters
        self.headers = headers
        self.maxConcurrentUploads = max(1, maxConcurrentUploads)
        self.interceptor = interceptor
        self.tokenManager = tokenManager
    }

    // MARK: - 链式闭包事件注册
    /// 注册单任务更新事件
    ///
    /// - Parameter handler: 任务更新回调
    /// - Returns: Self
    @discardableResult
    public func uploadDidUpdate(_ handler: @escaping (CryoUploadTask<Model>) -> Void) -> Self {
        self._onUploadDidUpdate = handler
        return self
    }
    /// 注册总体进度与批量状态变化事件
    ///
    /// - Parameter handler: 总体进度变化回调
    /// - Returns: Self
    @discardableResult
    public func onProgressUpdate(_ handler: @escaping (Double, CryoUploadBatchState) -> Void) -> Self {
        self._onProgressUpdate = handler
        return self
    }
    /// 注册任务列表整体变化事件
    ///
    /// - Parameter handler: 所有任务变化回调
    /// - Returns: Self
    @discardableResult
    public func onTasksUpdate(_ handler: @escaping ([CryoUploadTask<Model>]) -> Void) -> Self {
        self._onTasksUpdate = handler
        return self
    }
    /// 注册未完成任务列表变化事件
    ///
    /// - Parameter handler: 未完成任务变化回调
    /// - Returns: Self
    @discardableResult
    public func onActiveTasksUpdate(_ handler: @escaping ([CryoUploadTask<Model>]) -> Void) -> Self {
        self._onActiveTasksUpdate = handler
        return self
    }
    
    /// 注册已失败任务列表变化事件
    ///
    /// - Parameter handler: 未完成任务变化回调
    /// - Returns: Self
    @discardableResult
    public func onFailureTasksUpdated(_ handler: @escaping ([CryoUploadTask<Model>]) -> Void) -> Self {
        self._onFailureTasksUpdated = handler
        return self
    }
    
    
    /// 注册已完成任务列表变化事件
    ///
    /// - Parameter handler: 已完成任务变化回调
    /// - Returns: Self
    @discardableResult
    public func onCompletedTasksUpdate(_ handler: @escaping ([CryoUploadTask<Model>]) -> Void) -> Self {
        self._onCompletedTasksUpdate = handler
        return self
    }

    // MARK: - 任务注册与启动
    /// 添加上传任务（只需文件，API和参数全局统一）
    ///
    /// - Parameter files: 上传文件项数组
    /// - Returns: 新建任务ID
    ///
    /// ### 使用示例
    /// ```swift
    /// let taskID = await uploadManager.addTask(files: [fileItem])
    /// ```
    public func addTask(files: [CryoUploadFile]) -> UUID {
        let id = UUID()
        let task = CryoUploadTask<Model>(
            id: id,
            files: files,
            progress: 0,
            state: .idle,
            response: nil,
            cryoResult: nil,
            model: nil
        )
        tasks[id] = task
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        return id
    }
    
    /// 启动单任务
    ///
    /// - Parameter id: 任务ID
    public func startTask(id: UUID) {
        guard var task = tasks[id], [.idle, .paused, .cancelled, .failed].contains(task.state) else { return }
        if running.count < maxConcurrentUploads {
            task.state = .uploading
            tasks[id] = task
            pendingQueue.removeAll { $0 == id }
            running.insert(id)
            if let existing = task.response, attempts[id] != nil {
                existing.resume()
                return
            }
            task.progress = 0
            let attempt = UUID()
            attempts[id] = attempt
            let started = ProcessInfo.processInfo.systemUptime
            let authenticationContext = interceptor.authenticationSession == nil
                ? nil
                : RequestAuthenticationContext()
            let interceptorAdapter = InterceptorAdapter(
                interceptor: interceptor,
                tokenManager: tokenManager,
                authenticationSession: interceptor.authenticationSession,
                authenticationContext: authenticationContext
            )
            let files = task.files
            let request = session.upload(
                multipartFormData: { [parameters] multipart in
                    for item in files {
                        switch item.file {
                        case .fileData(let data):
                            let fileName = item.fileName ?? UUID().uuidString
                            let mimeType = item.mimeType ?? "application/octet-stream"
                            multipart.append(data, withName: item.name, fileName: fileName, mimeType: mimeType)
                        case .fileURL(let url):
                            let fileName = item.fileName ?? url.lastPathComponent
                            let mimeType = item.mimeType ?? mimeTypeForURL(url).mime
                            multipart.append(url, withName: item.name, fileName: fileName, mimeType: mimeType)
                        }
                    }
                    parameters?.forEach { key, value in
                        if let str = value as? String {
                            multipart.append(str.data(using: .utf8)!, withName: key)
                        }
                        if let int = value as? Int {
                            multipart.append("\(int)".data(using: .utf8)!, withName: key)
                        }
                        // 其它类型可扩展
                    }
                },
                to: uploadURL,
                headers: headers,
                interceptor: interceptorAdapter
            )
            .validate(statusCode: 200..<300)
            .uploadProgress { [weak self] progress in
                Task { await self?.onProgress(id: id, attempt: attempt, progress: progress.fractionCompleted) }
            }
            .response { [weak self] response in
                Task { await self?.onComplete(id: id, attempt: attempt, response: response, started: started) }
            }
            if !session.startRequestsImmediately { request.resume() }
            task.cryoResult = CryoResult(
                request: request, session: session, logging: logging,
                interceptor: self.interceptor,
                authenticationContext: authenticationContext
            )
            task.response = request
            tasks[id] = task
        } else {
            if !pendingQueue.contains(id) {
                pendingQueue.append(id)
            }
            task.state = .idle
            tasks[id] = task
        }
    }
    
    // MARK: - 单任务控制（暂停、恢复、取消、删除）
    
    /// 暂停任务
    /// - Parameter id: 任务ID
    public func pauseTask(id: UUID) {
        if var task = tasks[id], task.state == .uploading || pendingQueue.contains(id) {
            pendingQueue.removeAll { $0 == id }
            task.response?.suspend()
            running.remove(id)
            task.state = .paused
            tasks[id] = task
            notifyTaskListUpdate()
            notifyProgressAndBatchState()
            notifySingleTaskUpdate(task: task)
            Task { self.checkAndStartNext() }
        }
    }
    /// 恢复暂停的底层请求，失败或取消后重新创建上传。
    /// - Parameter id: 任务ID
    public func resumeTask(id: UUID) {
        startTask(id: id)
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        if let task = tasks[id] { notifySingleTaskUpdate(task: task) }
    }

    private func releaseTask(_ id: UUID) {
        pendingQueue.removeAll { $0 == id }
        attempts[id] = nil
        tasks[id]?.response?.cancel()
        if running.remove(id) != nil { Task { self.checkAndStartNext() } }
    }

    /// 取消任务(可恢复)
    /// 取消的任务不会出现在未完成任务组中
    /// 可通过`cancelledTasks`方法获取已取消的任务组
    /// 通过`resumeTask`、`batchResume`将已取消任务重新加入队列并开始任务
    /// - Parameter id: 任务ID
    public func cancelTask(id: UUID) {
        if var task = tasks[id], [.uploading, .paused, .idle, .failed].contains(task.state) {
            releaseTask(id)
            task.response = nil
            task.cryoResult = nil
            task.state = .cancelled
            tasks[id] = task
            notifyTaskListUpdate()
            notifyProgressAndBatchState()
            notifySingleTaskUpdate(task: task)
        }
    }
    
    /// 删除任务(无法恢复)
    /// - Parameter id: 任务ID
    public func deleteTask(id: UUID) {
        releaseTask(id)
        tasks[id] = nil
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
    }
    
    // MARK: - 批量任务控制
    
    /// 批量暂停
    /// - Parameter ids: 任务ID组
    public func batchPause(ids: [UUID]) {
        for id in ids { pauseTask(id: id) }
    }
    
    /// 批量开始
    /// - Parameter ids: 任务ID组
    public func batchResume(ids: [UUID]) {
        for id in ids { resumeTask(id: id) }
    }
    /// 批量取消
    /// - Parameter ids: 任务ID组
    public func batchCancel(ids: [UUID]) {
        for id in ids { cancelTask(id: id) }
    }
    /// 批量删除
    /// - Parameter ids: 任务ID组
    public func batchDelete(ids: [UUID]) {
        for id in ids { deleteTask(id: id) }
    }
    
    /// 取消全部任务(可恢复)
    /// 取消的任务不会出现在未完成任务组中
    /// 可通过`cancelledTasks`方法获取已取消的任务组
    /// 通过`resumeTask`、`batchResume`将已取消任务重新加入队列并开始任务
    public func cancelAllTasks() {
        let ids = allTaskIDs()
        for id in ids { cancelTask(id: id) }
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
    }
    
    /// 暂停全部任务
    public func stopAllTasks() {
        let ids = allTaskIDs()
        batchPause(ids: ids)
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
    }
    /// 删除全部任务
    public func deleteAllTasks() {
        let ids = allTaskIDs()
        for id in ids { deleteTask(id: id) }
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
    }
    
    /// 开启全部任务
    public func startAllTasks() {
        let ids = allTaskIDs()
        for id in ids { startTask(id: id) }
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
    }
    /// 取消所有已失败任务(可恢复)
    /// 取消的任务不会出现在未完成任务组中
    /// 可通过`cancelledTasks`方法获取已取消的任务组
    /// 通过`resumeTask`、`batchResume`将已取消任务重新加入队列并开始任务
    public func cancelAllFailedTasks() {
        let ids = failedTasks().map { $0.id }
        for id in ids { cancelTask(id: id) }
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
    }
    /// 删除所有已失败任务(不可恢复,彻底删除任务)
    public func deleteAllFailedTasks() {
        let ids = failedTasks().map { $0.id }
        for id in ids { deleteTask(id: id) }
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
    }
    
    // MARK: - 上传进度与完成回调
    private func onProgress(id: UUID, attempt: UUID, progress: Double) async {
        guard attempts[id] == attempt, running.contains(id), var task = tasks[id] else { return }
        task.progress = progress
        tasks[id] = task
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        notifySingleTaskUpdate(task: task)
    }
    private func onComplete(id: UUID, attempt: UUID, response: AFDataResponse<Data?>, started: TimeInterval) async {
        guard attempts[id] == attempt, var task = tasks[id] else { return }
        attempts[id] = nil
        pendingQueue.removeAll { $0 == id }
        var logFailure: CryoFailure?
        running.remove(id)

        // 取消优先
        if let afError = response.error?.asAFError, afError.isExplicitlyCancelledError {
            task.state = .cancelled
            let failure = CryoFailure(
                kind: .cancelled,
                message: "请求已取消",
                statusCode: response.response?.statusCode,
                responseData: response.data,
                underlyingError: afError
            ).attachingAuthenticationRevision(task.cryoResult?.authenticationContext?.revision)
            interceptor.handleFailure(failure, request: response.request)
        } else if let error = response.error as NSError?, error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled {
            task.state = .cancelled
            let failure = CryoFailure(
                kind: .cancelled,
                message: "请求已取消",
                statusCode: response.response?.statusCode,
                responseData: response.data,
                underlyingError: error
            ).attachingAuthenticationRevision(task.cryoResult?.authenticationContext?.revision)
            interceptor.handleFailure(failure, request: response.request)
        } else if let recorded = task.cryoResult?.authenticationContext?.recordedHTTPFailure(status: response.response?.statusCode) {
            task.state = .failed
            logFailure = recorded.failure
            if !recorded.consumed { interceptor.handleFailure(recorded.failure, request: response.request) }
        } else {
            // 在 actor 内同步处理业务拦截和模型解析，避免并发回调覆盖状态
            switch self.interceptor.interceptResponse(response) {
            case .success(let businessData):
                task.progress = 1.0
                task.state = .completed
                if let json = try? JSON(data: businessData) {
                    task.model = json.toModel(Model.self)
                }
            case .failure(let error):
                task.state = .failed
                let failure = CryoFailure.wrapping(
                    error,
                    response: response.response,
                    responseData: response.data,
                    authenticationRevision: task.cryoResult?.authenticationContext?.revision
                )
                logFailure = failure
                interceptor.handleFailure(failure, request: response.request)
            }
        }

        if let request = task.response, task.state != .cancelled {
            logging.write(request, started: started, data: response.data, failure: logFailure)
        }
        tasks[id] = task
        notifyTaskListUpdate()
        notifyProgressAndBatchState()
        notifySingleTaskUpdate(task: task)
        checkAndStartNext()
    }
    
    // MARK: - 调度与并发控制
    private func checkAndStartNext() {
        while running.count < maxConcurrentUploads, !pendingQueue.isEmpty {
            let nextId = pendingQueue.removeFirst()
            if let task = tasks[nextId], task.state == .idle {
                startTask(id: nextId)
            }
        }
        notifyProgressAndBatchState()
    }

    // MARK: - 事件推送
    /// 通知单个任务变化
    private func notifySingleTaskUpdate(task: CryoUploadTask<Model>) {
//        _onUploadDidUpdate?(task)
        if let handler = _onUploadDidUpdate {
            Task { await MainActor.run { handler(task) } }
        }
    }
    /// 通知任务列表变化
    private func notifyTaskListUpdate() {
        let all = allTasks()
        let active = activeTasks()
        let completed = completedTasks()
        let failed = failedTasks()
        if let handler = _onTasksUpdate {
            Task { await MainActor.run { handler(all) } }
        }
        if let handler = _onActiveTasksUpdate {
            Task { await MainActor.run { handler(active) } }
        }
        if let handler = _onCompletedTasksUpdate {
            Task { await MainActor.run { handler(completed) } }
        }
        if let handler = _onFailureTasksUpdated {
            Task { await MainActor.run { handler(failed) } }
        }
//        _onTasksUpdate?(all)
//        _onActiveTasksUpdate?(active)
//        _onCompletedTasksUpdate?(completed)
//        _onFailureTasksUpdated?(failed)
    }
    /// 通知总体进度和批量状态
    private func notifyProgressAndBatchState() {
        let progress = calcOverallProgress()
        let batch = calcBatchState()
//        _onProgressUpdate?(progress, batch)
        if let handler = _onProgressUpdate {
            Task { await MainActor.run { handler(progress,batch) } }
        }
    }
    
    // MARK: - 进度与批量状态计算
    private func calcOverallProgress() -> Double {
        let validTasks = tasks.values.filter { $0.state != .cancelled }
        guard !validTasks.isEmpty else { return 1.0 }
        let sum = validTasks.map { min($0.progress, 1.0) }.reduce(0, +)
        return sum / Double(validTasks.count)
    }
    private func calcBatchState() -> CryoUploadBatchState {
        let validTasks = tasks.values.filter { $0.state != .cancelled }
        if validTasks.isEmpty { return .idle }
        let completedCount = validTasks.filter { $0.state == .completed }.count
        let pausedCount = validTasks.filter { $0.state == .paused }.count
        let uploadingCount = validTasks.filter { $0.state == .uploading }.count
        let idleCount = validTasks.filter { $0.state == .idle }.count
        if completedCount == validTasks.count { return .completed }
        if pausedCount == validTasks.count { return .paused }
        if uploadingCount > 0 { return .uploading }
        if idleCount > 0 && uploadingCount == 0 && pausedCount == 0 { return .idle }
        if pausedCount > 0 && uploadingCount == 0 { return .paused }
        return .idle
    }

    // MARK: - 查询接口
    /// 获取所有任务
    ///
    /// - Returns: 所有上传任务
    public func allTasks() -> [CryoUploadTask<Model>] {
        Array(tasks.values)
    }
    /// 获取所有未完成（进行中/待处理/失败/暂停）任务
    ///
    /// - Returns: 未完成任务列表
    public func activeTasks() -> [CryoUploadTask<Model>] {
        tasks.values.filter { $0.state != .completed && $0.state != .cancelled }
    }
    /// 获取所有已完成任务
    ///
    /// - Returns: 已完成任务列表
    public func completedTasks() -> [CryoUploadTask<Model>] {
        tasks.values.filter { $0.state == .completed }
    }
    /// 获取所有已失败任务
    ///
    /// - Returns: 已失败任务列表
    public func failedTasks() -> [CryoUploadTask<Model>] {
        tasks.values.filter { $0.state == .failed }
    }
    /// 获取所有已取消任务
    ///
    /// - Returns: 已取消任务列表
    public func cancelledTasks() -> [CryoUploadTask<Model>] {
        tasks.values.filter { $0.state == .cancelled }
    }
    /// 获取指定任务
    ///
    /// - Parameter id: 任务ID
    /// - Returns: 指定上传任务
    public func getTask(id: UUID) -> CryoUploadTask<Model>? {
        tasks[id]
    }
    /// 获取所有任务ID
    ///
    /// - Returns: 所有任务ID
    public func allTaskIDs() -> [UUID] {
        Array(tasks.keys)
    }
}
