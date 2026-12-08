import Darwin
import Foundation

struct ProcessRunResult: Equatable, Sendable {
    let executablePath: String
    let arguments: [String]
    let exitCode: Int32
    let terminationReason: Process.TerminationReason
    let stdout: Data
    let stderr: Data
    let stdoutTruncated: Bool
    let stderrTruncated: Bool
    let duration: TimeInterval

    var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    var stderrString: String { String(decoding: stderr, as: UTF8.self) }
}

enum ProcessRunnerError: LocalizedError, Equatable {
    case invalidExecutable(String)
    case invalidArgument(String)
    case launchFailed(String)
    case cancelled(partial: ProcessRunResult?)
    case timedOut(seconds: TimeInterval, partial: ProcessRunResult?)

    var errorDescription: String? {
        switch self {
        case .invalidExecutable(let path):
            return "可执行文件无效或不存在：\(path)。"
        case .invalidArgument(let detail):
            return "进程参数不合法：\(detail)。"
        case .launchFailed(let reason):
            return "无法启动外部进程：\(reason)。"
        case .cancelled:
            return "外部命令执行已取消。"
        case .timedOut(let seconds, _):
            return String(format: "外部命令执行超时（%.1f 秒）。", seconds)
        }
    }
}

final class ProcessRegistry: @unchecked Sendable {
    static let shared = ProcessRegistry()

    private struct Entry {
        let id: UUID
        let process: Process
        let executablePath: String
        let startedAt: Date
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]

    private init() {}

    func register(id: UUID, process: Process, executablePath: String) {
        lock.lock()
        entries[id] = Entry(id: id, process: process, executablePath: executablePath, startedAt: Date())
        lock.unlock()
    }

    func unregister(id: UUID) {
        lock.lock()
        entries.removeValue(forKey: id)
        lock.unlock()
    }

    var activeCount: Int {
        lock.lock()
        let count = entries.count
        lock.unlock()
        return count
    }

    func terminateAll() {
        lock.lock()
        let snapshot = Array(entries.values)
        lock.unlock()

        let running = snapshot.map(\.process).filter(\.isRunning)
        guard !running.isEmpty else { return }

        for process in running {
            process.terminate()
        }

        // Wait up to 250ms for graceful termination before sending SIGKILL.
        for _ in 0..<5 {
            if !running.contains(where: \.isRunning) { break }
            usleep(50_000)
        }

        for process in running where process.isRunning {
            let pid = process.processIdentifier
            if pid > 0 {
                Darwin.kill(pid, SIGKILL)
            }
        }
    }
}

final class ProcessHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelHandler: (() -> Void)?
    private(set) var isCancelled = false

    func bind(_ handler: @escaping () -> Void) {
        lock.lock()
        let alreadyCancelled = isCancelled
        if !alreadyCancelled {
            cancelHandler = handler
        }
        lock.unlock()
        if alreadyCancelled {
            handler()
        }
    }

    func cancel() {
        lock.lock()
        if isCancelled {
            lock.unlock()
            return
        }
        isCancelled = true
        let handler = cancelHandler
        cancelHandler = nil
        lock.unlock()
        handler?()
    }

    func clear() {
        lock.lock()
        cancelHandler = nil
        lock.unlock()
    }
}

private final class BoundedStreamBuffer {
    private let maxBytes: Int
    private let onLine: (@Sendable (String) -> Void)?
    private var storage = Data()
    private var partialLine = Data()
    private(set) var truncated = false
    private let maxLineBytes = 64 * 1024

    init(maxBytes: Int, onLine: (@Sendable (String) -> Void)?) {
        self.maxBytes = maxBytes
        self.onLine = onLine
    }

    func append(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard !bytes.isEmpty else { return }
        if storage.count < maxBytes {
            let remaining = maxBytes - storage.count
            let copyCount = min(bytes.count, remaining)
            if let base = bytes.baseAddress {
                storage.append(base, count: copyCount)
            }
            if copyCount < bytes.count {
                truncated = true
            }
        } else {
            truncated = true
        }

        guard let onLine else { return }
        var start = 0
        for idx in 0..<bytes.count {
            if bytes[idx] == 0x0A {
                appendPartial(bytes, range: start..<idx)
                emitPartialLine(to: onLine)
                start = idx + 1
            }
        }
        if start < bytes.count {
            appendPartial(bytes, range: start..<bytes.count)
        }
    }

    func finish(emitUnterminatedLine: Bool = true) -> Data {
        if emitUnterminatedLine, let onLine, !partialLine.isEmpty {
            emitPartialLine(to: onLine)
        }
        return storage
    }

    private func appendPartial(_ bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) {
        guard !range.isEmpty, partialLine.count < maxLineBytes, let base = bytes.baseAddress else { return }
        let remaining = maxLineBytes - partialLine.count
        let count = min(range.count, remaining)
        partialLine.append(base.advanced(by: range.lowerBound), count: count)
    }

    private func emitPartialLine(to callback: @Sendable (String) -> Void) {
        if partialLine.last == 0x0D {
            partialLine.removeLast()
        }
        let line = String(decoding: partialLine, as: UTF8.self)
        partialLine.removeAll(keepingCapacity: true)
        callback(line)
    }
}

enum SafeProcessRunner {
    static let defaultMaxOutputBytes = 8 * 1024 * 1024

    static func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval = 30.0,
        maxOutputBytes: Int = defaultMaxOutputBytes,
        handle: ProcessHandle? = nil,
        emitUnterminatedStdoutLine: Bool = true,
        onStdoutLine: (@Sendable (String) -> Void)? = nil,
        onStderrLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> ProcessRunResult {
        try Task.checkCancellation()

        guard executableURL.isFileURL else {
            throw ProcessRunnerError.invalidExecutable(executableURL.absoluteString)
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: executableURL.path, isDirectory: &isDir),
              !isDir.boolValue,
              fm.isExecutableFile(atPath: executableURL.path) else {
            throw ProcessRunnerError.invalidExecutable(executableURL.path)
        }
        for arg in arguments where arg.utf8.contains(0) {
            throw ProcessRunnerError.invalidArgument("包含 NUL 字节")
        }

        let coordinator = ProcessCoordinator(
            executableURL: executableURL,
            arguments: arguments,
            timeout: timeout,
            maxOutputBytes: max(1024, maxOutputBytes),
            handle: handle,
            emitUnterminatedStdoutLine: emitUnterminatedStdoutLine,
            onStdoutLine: onStdoutLine,
            onStderrLine: onStderrLine
        )

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await coordinator.start()
        } onCancel: {
            coordinator.cancel()
        }
    }
}

private final class ProcessCoordinator: @unchecked Sendable {
    private let id = UUID()
    private let executableURL: URL
    private let arguments: [String]
    private let timeout: TimeInterval
    private let handle: ProcessHandle?
    private let emitUnterminatedStdoutLine: Bool
    private let queue = DispatchQueue(label: "local.dylan.ip-switcher.process.\(UUID().uuidString)")
    private let startTime = DispatchTime.now()

    private let process = Process()
    private let stdoutBuffer: BoundedStreamBuffer
    private let stderrBuffer: BoundedStreamBuffer

    private var stdoutReadSource: DispatchSourceRead?
    private var stderrReadSource: DispatchSourceRead?
    private var continuation: CheckedContinuation<ProcessRunResult, Error>?
    private var timeoutWorkItem: DispatchWorkItem?
    private var killWorkItem: DispatchWorkItem?
    private var drainWorkItem: DispatchWorkItem?

    private var launched = false
    private var terminated = false
    private var stdoutEOF = false
    private var stderrEOF = false
    private var cancelled = false
    private var timedOut = false
    private var stopInitiated = false
    private var completed = false

    init(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval,
        maxOutputBytes: Int,
        handle: ProcessHandle?,
        emitUnterminatedStdoutLine: Bool,
        onStdoutLine: (@Sendable (String) -> Void)?,
        onStderrLine: (@Sendable (String) -> Void)?
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.timeout = timeout
        self.handle = handle
        self.emitUnterminatedStdoutLine = emitUnterminatedStdoutLine
        self.stdoutBuffer = BoundedStreamBuffer(maxBytes: maxOutputBytes, onLine: onStdoutLine)
        self.stderrBuffer = BoundedStreamBuffer(maxBytes: maxOutputBytes, onLine: onStderrLine)
    }

    func start() async throws -> ProcessRunResult {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                self.continuation = cont
                if self.cancelled || self.handle?.isCancelled == true {
                    self.cancelled = true
                    self.finishIfReady(force: true)
                    return
                }
                self.launchProcess()
            }
        }
    }

    func cancel() {
        queue.async {
            self.initiateStop(timedOut: false)
        }
    }

    private static func makePipeFDs() throws -> (readFD: Int32, writeFD: Int32) {
        var fds: [Int32] = [-1, -1]
        guard Darwin.pipe(&fds) == 0 else {
            throw ProcessRunnerError.launchFailed("创建管道失败（errno \(errno)）")
        }
        let readFD = fds[0]
        let writeFD = fds[1]
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeFD, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(readFD, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(readFD, F_SETFL, flags | O_NONBLOCK)
        }
        return (readFD, writeFD)
    }

    private func makeReadSource(fd: Int32, buffer: BoundedStreamBuffer, markEOF: @escaping () -> Void) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, !self.completed else { return }
            var chunk = [UInt8](repeating: 0, count: 16_384)
            while true {
                let n = chunk.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.read(fd, base, raw.count)
                }
                if n > 0 {
                    chunk.withUnsafeBufferPointer { ptr in
                        buffer.append(UnsafeBufferPointer(rebasing: ptr.prefix(n)))
                    }
                } else if n == 0 {
                    markEOF()
                    if !source.isCancelled {
                        source.cancel()
                    }
                    self.finishIfReady(force: false)
                    break
                } else {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    markEOF()
                    if !source.isCancelled {
                        source.cancel()
                    }
                    self.finishIfReady(force: false)
                    break
                }
            }
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        return source
    }

    private func launchProcess() {
        let outPair: (readFD: Int32, writeFD: Int32)
        let errPair: (readFD: Int32, writeFD: Int32)
        do {
            outPair = try Self.makePipeFDs()
            do {
                errPair = try Self.makePipeFDs()
            } catch {
                Darwin.close(outPair.readFD)
                Darwin.close(outPair.writeFD)
                throw error
            }
        } catch {
            completed = true
            handle?.clear()
            continuation?.resume(throwing: error)
            continuation = nil
            return
        }

        let outSource = makeReadSource(fd: outPair.readFD, buffer: stdoutBuffer) { [weak self] in
            self?.stdoutEOF = true
        }
        let errSource = makeReadSource(fd: errPair.readFD, buffer: stderrBuffer) { [weak self] in
            self?.stderrEOF = true
        }
        stdoutReadSource = outSource
        stderrReadSource = errSource
        outSource.resume()
        errSource.resume()

        let outWriteHandle = FileHandle(fileDescriptor: outPair.writeFD, closeOnDealloc: false)
        let errWriteHandle = FileHandle(fileDescriptor: errPair.writeFD, closeOnDealloc: false)

        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outWriteHandle
        process.standardError = errWriteHandle

        process.terminationHandler = { [weak self] _ in
            guard let strongSelf = self else { return }
            strongSelf.queue.async {
                strongSelf.terminated = true
                if strongSelf.stopInitiated {
                    strongSelf.schedulePostStopDrain()
                }
                strongSelf.finishIfReady(force: false)
            }
        }

        do {
            try process.run()
            Darwin.close(outPair.writeFD)
            Darwin.close(errPair.writeFD)
            launched = true
            ProcessRegistry.shared.register(id: id, process: process, executablePath: executableURL.path)
            handle?.bind { [weak self] in
                self?.cancel()
            }
            if timeout > 0 {
                let item = DispatchWorkItem { [weak self] in
                    self?.initiateStop(timedOut: true)
                }
                timeoutWorkItem = item
                queue.asyncAfter(deadline: .now() + timeout, execute: item)
            }
            if cancelled || handle?.isCancelled == true {
                initiateStop(timedOut: false)
            }
        } catch {
            Darwin.close(outPair.writeFD)
            Darwin.close(errPair.writeFD)
            cancelSources()
            process.terminationHandler = nil
            completed = true
            handle?.clear()
            continuation?.resume(throwing: ProcessRunnerError.launchFailed(error.localizedDescription))
            continuation = nil
        }
    }

    private func initiateStop(timedOut: Bool) {
        if timedOut {
            self.timedOut = true
        } else {
            self.cancelled = true
        }
        guard launched, !stopInitiated, !completed else { return }
        stopInitiated = true

        if process.isRunning {
            process.terminate()
            let pid = process.processIdentifier
            let killItem = DispatchWorkItem { [weak self] in
                guard let self, !self.completed else { return }
                if self.process.isRunning, pid > 0 {
                    Darwin.kill(pid, SIGKILL)
                }
                self.schedulePostStopDrain()
            }
            killWorkItem = killItem
            queue.asyncAfter(deadline: .now() + 0.3, execute: killItem)
        } else {
            schedulePostStopDrain()
        }
    }

    private func schedulePostStopDrain() {
        guard drainWorkItem == nil, !completed else { return }
        let drain = DispatchWorkItem { [weak self] in
            self?.finishIfReady(force: true)
        }
        drainWorkItem = drain
        queue.asyncAfter(deadline: .now() + 0.4, execute: drain)
    }

    private func cancelSources() {
        if let s = stdoutReadSource, !s.isCancelled { s.cancel() }
        if let s = stderrReadSource, !s.isCancelled { s.cancel() }
        stdoutReadSource = nil
        stderrReadSource = nil
    }

    private func finishIfReady(force: Bool) {
        guard !completed else { return }
        if !force {
            guard terminated, stdoutEOF, stderrEOF else { return }
        }
        completed = true

        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        killWorkItem?.cancel()
        killWorkItem = nil
        drainWorkItem?.cancel()
        drainWorkItem = nil

        cancelSources()
        process.terminationHandler = nil
        handle?.clear()
        if launched {
            ProcessRegistry.shared.unregister(id: id)
        }

        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startTime.uptimeNanoseconds) / 1_000_000_000.0
        let outData = stdoutBuffer.finish(emitUnterminatedLine: emitUnterminatedStdoutLine)
        let errData = stderrBuffer.finish()

        guard let cont = continuation else { return }
        continuation = nil

        if !launched {
            cont.resume(throwing: ProcessRunnerError.cancelled(partial: nil))
            return
        }

        let exitCode: Int32
        let terminationReason: Process.TerminationReason
        if process.isRunning {
            let pid = process.processIdentifier
            if pid > 0 {
                Darwin.kill(pid, SIGKILL)
            }
            exitCode = -1
            terminationReason = .uncaughtSignal
        } else {
            exitCode = process.terminationStatus
            terminationReason = process.terminationReason
        }

        let result = ProcessRunResult(
            executablePath: executableURL.path,
            arguments: arguments,
            exitCode: exitCode,
            terminationReason: terminationReason,
            stdout: outData,
            stderr: errData,
            stdoutTruncated: stdoutBuffer.truncated,
            stderrTruncated: stderrBuffer.truncated,
            duration: elapsed
        )

        if timedOut {
            cont.resume(throwing: ProcessRunnerError.timedOut(seconds: timeout, partial: result))
        } else if cancelled {
            cont.resume(throwing: ProcessRunnerError.cancelled(partial: result))
        } else {
            cont.resume(returning: result)
        }
    }
}
