import Foundation

/// An exclusive kernel lock on one file, held by an open descriptor for as long as this
/// value lives (`flock(2)`; architecture review 2026-11, mac-platform#2).
///
/// It is the kernel's, not the file's: the lock goes with the descriptor, so a process that
/// crashes or is killed leaves no lock behind, and the file it leaves on disk blocks nothing.
/// A PID or marker file would survive the crash and make every later launch exit, which is
/// why the lock is never a file's presence or contents.
///
/// The descriptor is closed on exec (`O_CLOEXEC`), so no child process inherits the lock.
/// Two descriptors of the same file in one process conflict as two processes do, because
/// `flock` locks an open file description; that is how `ProcessInstanceLockTests` reach the
/// held case without a second process.
final class ProcessInstanceLock {
    enum Acquisition {
        /// The lock is held for as long as the value lives.
        case acquired(ProcessInstanceLock)
        /// Another open description holds it: another process, or another value of this
        /// type for the same file.
        case heldElsewhere
        /// The file could not be opened or locked for another reason (`errno`). Nothing is
        /// known about other processes.
        case unavailable(errno: Int32)
    }

    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        close(descriptor)
    }

    /// Opens (creating if needed) the file at `url` and takes the lock without waiting.
    static func acquire(at url: URL) -> Acquisition {
        let opened = url.withUnsafeFileSystemRepresentation { path -> (descriptor: Int32, errno: Int32) in
            guard let path else { return (-1, EINVAL) }
            let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            return (descriptor, descriptor >= 0 ? 0 : errno)
        }
        let descriptor = opened.descriptor
        guard descriptor >= 0 else {
            return .unavailable(errno: opened.errno)
        }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            return .acquired(ProcessInstanceLock(descriptor: descriptor))
        }
        let lockError = errno
        close(descriptor)
        return lockError == EWOULDBLOCK ? .heldElsewhere : .unavailable(errno: lockError)
    }
}
