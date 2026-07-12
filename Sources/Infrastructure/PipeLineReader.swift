import Foundation

/// Line-wise async reader over one pipe, built on `readabilityHandler` (a
/// per-handle dispatch read source) instead of `FileHandle.AsyncBytes`.
///
/// Why not `.bytes.lines`: AsyncBytes services every instance's blocking
/// `read(2)` on ONE shared serial queue process-wide. A read parked on a
/// silent pipe holds that queue, starving every other AsyncBytes consumer —
/// bytes already sitting in *their* pipes are not delivered until the parked
/// read returns. The lived incident (2026-07-04): `ClaudeCLIAgent` drained a
/// child's stderr (silent for whole turns) with one AsyncBytes while reading
/// stream-json from stdout with another, so every stdout event of a turn
/// arrived in a single burst the moment the child exited (stderr EOF released
/// the queue) — the GUI showed the entire turn timestamped alike, and N
/// parallel sessions' stdout reads would starve each other the same way.
/// `readabilityHandler` registers an independent dispatch source per handle:
/// no shared queue, no cross-pipe starvation. This type adds the line
/// splitting `AsyncLineSequence` provides (LF separation, one trailing
/// CR trimmed, a final unterminated tail flushed as its own line).
///
/// Single-consumer by design (mirrors the taken-iterator discipline in
/// `ClaudeCLIAgent`): one `nextLine()` in flight at a time, never shared
/// across tasks. On task cancellation the chunk stream finishes early and
/// `nextLine` returns `nil`; callers observe the cancellation via
/// `Task.checkCancellation()` — the same shape the AsyncBytes read had, where
/// cancellation unblocked as an EOF.
final class PipeLineReader {
    private var chunks: AsyncStream<Data>.Iterator
    private var buffer = Data()
    private var finished = false

    init(_ handle: FileHandle) {
        let stream = AsyncStream<Data>(bufferingPolicy: .unbounded) { continuation in
            handle.readabilityHandler = { fileHandle in
                let data = fileHandle.availableData
                if data.isEmpty {
                    // EOF: the write end closed (child exited). Unregister
                    // first — at EOF the handler would otherwise keep firing.
                    fileHandle.readabilityHandler = nil
                    continuation.finish()
                } else {
                    continuation.yield(data)
                }
            }
            continuation.onTermination = { _ in
                handle.readabilityHandler = nil
            }
        }
        chunks = stream.makeAsyncIterator()
    }

    /// The next LF-terminated line (without its terminator, one trailing CR
    /// trimmed), the unterminated tail once the stream ends, then `nil`
    /// forever. Decoding is lossy-UTF8 — a torn multibyte sequence cannot
    /// occur mid-line (0x0A never appears inside a UTF-8 continuation), and a
    /// malformed byte from the child must not kill the whole stream.
    func nextLine() async -> String? {
        while true {
            if let newlineIndex = buffer.firstIndex(of: 0x0A) {
                var line = Data(buffer[buffer.startIndex..<newlineIndex])
                buffer = Data(buffer[buffer.index(after: newlineIndex)...])
                if line.last == 0x0D { line.removeLast() }
                return String(decoding: line, as: UTF8.self)
            }
            if finished {
                guard !buffer.isEmpty else { return nil }
                var line = buffer
                buffer = Data()
                if line.last == 0x0D { line.removeLast() }
                return String(decoding: line, as: UTF8.self)
            }
            if let chunk = await chunks.next() {
                buffer.append(chunk)
            } else {
                finished = true
            }
        }
    }
}
