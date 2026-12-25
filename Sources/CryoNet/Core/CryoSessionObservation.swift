import Foundation

/// 单个登录状态订阅。持有此对象以持续接收事件，释放后自动停止。
@MainActor
public final class CryoSessionObservation {
    fileprivate var handler: (@MainActor (Bool) -> Void)?
    private let cleanup: @Sendable () -> Void

    fileprivate init(handler: @escaping @MainActor (Bool) -> Void,
                     cleanup: @escaping @Sendable () -> Void) {
        self.handler = handler
        self.cleanup = cleanup
    }

    /// 立即停止当前订阅并释放回调。可重复调用，不影响其他订阅。
    public func cancel() {
        guard handler != nil else { return }
        handler = nil
        cleanup()
    }

    deinit { cleanup() }
}

/// 会话仅弱引用监听对象，回调释放不依赖下一次状态变化。
@MainActor
final class LoginObservers {
    private struct Entry {
        weak var observation: CryoSessionObservation?
    }

    private var entries: [UUID: Entry] = [:]
    private var streams: [UUID: AsyncStream<Bool>.Continuation] = [:]

    func add(_ handler: @escaping @MainActor (Bool) -> Void) -> CryoSessionObservation {
        let id = UUID()
        let observation = CryoSessionObservation(handler: handler) { [weak self] in
            Task { @MainActor [weak self] in self?.entries[id] = nil }
        }
        entries[id] = Entry(observation: observation)
        return observation
    }

    func stream(initial: Bool) -> AsyncStream<Bool> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in self?.streams[id] = nil }
        }
        streams[id] = continuation
        continuation.yield(initial)
        return stream
    }

    /// 观察者可同步触发下一次提交，此时停止派发过期状态。
    func publish(_ value: Bool, isCurrent: () -> Bool) {
        for stream in streams.values { stream.yield(value) }
        for entry in entries.values {
            guard isCurrent() else { break }
            entry.observation?.handler?(value)
        }
    }

    deinit {
        for stream in streams.values { stream.finish() }
    }
}
