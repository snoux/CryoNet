import Alamofire
import Foundation

/// 同一个结果的副本共用计数。回调式订阅持续到请求结束，异步订阅可以独立取消。
final class RequestConsumers: @unchecked Sendable {
    @TaskLocal static var registeringAsync = false
    private let lock = NSLock()
    private var count = 0

    func retainCallback() {
        if !Self.registeringAsync { acquire() }
    }

    func acquire() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    func release(_ request: Request, cancelled: Bool) {
        lock.lock()
        count -= 1
        let shouldCancel = cancelled && count == 0
        lock.unlock()
        if shouldCancel { request.cancel() }
    }
}

extension CryoResult {
    /// 每个订阅独立结束，晚到的回调由已终止的 continuation 忽略。
    func awaitResponse<Value>(_ register: (AsyncThrowingStream<Value, Error>.Continuation) -> Void) async throws -> Value {
        consumers.acquire()
        defer { consumers.release(request, cancelled: Task.isCancelled) }
        try Task.checkCancellation()
        let values = AsyncThrowingStream<Value, Error> { continuation in
            RequestConsumers.$registeringAsync.withValue(true) { register(continuation) }
        }
        var iterator = values.makeAsyncIterator()
        guard let value = try await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return value
    }
}
