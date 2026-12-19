import Foundation
import ZyfixerDictionary

/// Watches Apple's user lexicon and its folder through file events (no timer). The loop takes each change
/// (`takeChange`) and asks `shrank()`, which compares the row count and the newest Seed with the ones seen last: both go
/// down only when Apple cuts the lexicon or another lexicon is put in its place; Zyfixer's own swaps make them go up.
final class LexiconWatch {
    let lexicon: String
    private let queue = DispatchQueue(label: "app.zyfixer.lexiconWatch")
    private var folderSource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var fileInode: UInt64 = 0
    private let lock = NSLock()
    private var changed = false
    /// Read and written by the loop's thread only.
    private var last: (count: Int, maxSeed: Int64)?

    init(lexicon: String) { self.lexicon = lexicon }

    func start() {
        queue.sync {
            let fd = open((lexicon as NSString).deletingLastPathComponent, O_EVTONLY)
            if fd >= 0 {
                let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename],
                                                                       queue: queue)
                source.setEventHandler { [weak self] in self?.somethingChanged() }
                source.setCancelHandler { close(fd) }
                source.resume()
                folderSource = source
            }
            watchFile()
        }
    }

    func stop() {
        queue.sync {
            folderSource?.cancel()
            folderSource = nil
            fileSource?.cancel()
            fileSource = nil
        }
    }

    /// Swapping a lexicon in renames another file onto the path, so the file watched before is no longer the lexicon.
    private func watchFile() {
        var info = stat()
        guard stat(lexicon, &info) == 0 else {
            fileSource?.cancel()
            fileSource = nil
            return
        }
        guard fileSource == nil || UInt64(info.st_ino) != fileInode else { return }
        fileSource?.cancel()
        fileSource = nil
        let fd = open(lexicon, O_EVTONLY)
        guard fd >= 0 else { return }
        fileInode = UInt64(info.st_ino)
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename],
                                                               queue: queue)
        source.setEventHandler { [weak self] in self?.somethingChanged() }
        source.setCancelHandler { close(fd) }
        source.resume()
        fileSource = source
    }

    private func somethingChanged() {
        watchFile()
        lock.lock()
        changed = true
        lock.unlock()
    }

    /// True once after the lexicon or its folder changed.
    func takeChange() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let was = changed
        changed = false
        return was
    }

    /// Reads the lexicon's size and remembers it: true when it has fewer rows or an older newest Seed than seen last.
    /// When it cannot be read now (Apple writing it) the change is kept, to be looked at again on the next turn.
    func shrank() -> Bool {
        guard let now = lexiconSize(lexicon) else {
            lock.lock()
            changed = true
            lock.unlock()
            return false
        }
        defer { last = now }
        guard let last else { return false }
        return now.count < last.count || now.maxSeed < last.maxSeed
    }

    /// Remembers the lexicon's size as it is now: at start, and after Zyfixer swapped its own copy in.
    func remember() {
        if let now = lexiconSize(lexicon) { last = now }
    }

    /// The size seen last, telling one cut from the next.
    var lastSeen: String { last.map { "\($0.count)\u{2}\($0.maxSeed)" } ?? "" }
}

/// The loop's state for putting back what Apple cut (`Phase2Loop.restoreLexiconWhenIdle`).
struct LexiconRestoreState {
    var watch: LexiconWatch?
    var requested = false
    /// The lexicon's size when the restore was asked for: after two failures in a row it is not tried again until the
    /// next cut gives another size.
    var key = ""
    var retryStop = ApplyRetryStop()
    /// Steady seconds (`Phase2Loop.steadySeconds`) before which it is not tried.
    var nextTryAt: Double = 0
    /// Times in a row the restore found the user typing (exit 3) since it last went through or the lexicon was cut again.
    var typingBackoffCount = 0

    /// Asked for at the lexicon's size `key`. A cut seen while running (`cutSeenAt`) waits 10 seconds first, so the
    /// restore does not come right after Apple's own write-back; the look at start does not wait.
    mutating func ask(key: String, cutSeenAt now: Double?) {
        requested = true
        self.key = key
        retryStop.waitingWords(key)
        guard let now else { return }
        typingBackoffCount = 0
        nextTryAt = max(nextTryAt, now + 10)
    }

    /// Someone is composing: once asked for, the restore waits until 5 seconds after the last time this was seen.
    mutating func composing(now: Double) {
        guard requested else { return }
        nextTryAt = max(nextTryAt, now + 5)
    }

    /// The restore found the user typing (exit 3): waits 15, 30, then 60 seconds each time. Not counted as a failure.
    mutating func foundTyping(now: Double) {
        typingBackoffCount += 1
        nextTryAt = now + min(60, 15 * pow(2, Double(typingBackoffCount - 1)))
    }

    mutating func succeeded() {
        requested = false
        typingBackoffCount = 0
        retryStop.succeeded()
    }
}
