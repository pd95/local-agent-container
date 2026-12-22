import Darwin
import Foundation

final class VMRestoreImageFileLease {
    enum Access {
        case read
        case change
    }

    let url: URL
    private let device: dev_t
    private let inode: ino_t
    private var descriptor: Int32

    init(_ location: URL, access: Access) throws {
        let url = access == .read ? location.resolvingSymlinksInPath().standardizedFileURL : location
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            throw AgentVMError("Could not open the restore image: \(String(cString: strerror(errno)))")
        }
        var file = stat()
        do {
            guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG else {
                throw AgentVMError("The restore image must be a regular file.")
            }
            let lock = access == .read ? LOCK_SH : LOCK_EX
            if flock(fd, lock | LOCK_NB) != 0 {
                let code = errno
                if code == EWOULDBLOCK {
                    throw AgentVMError("This restore image is in use. Try again when the operation finishes.")
                }
                // Keep readable external files usable on file systems without advisory locking.
                guard access == .read, code == ENOTSUP || code == EOPNOTSUPP || code == ENOSYS else {
                    throw AgentVMError("Could not lock the restore image: \(String(cString: strerror(code)))")
                }
            }
            var current = stat()
            guard lstat(url.path, &current) == 0, file.st_dev == current.st_dev, file.st_ino == current.st_ino else {
                throw AgentVMError("The restore image changed while opening it.")
            }
        } catch {
            Darwin.close(fd)
            throw error
        }
        self.url = url
        device = file.st_dev
        inode = file.st_ino
        descriptor = fd
    }

    deinit { release() }

    func holds(_ identity: VMFileIdentity) -> Bool {
        descriptor >= 0 && device == identity.device && inode == identity.inode
    }

    func release() {
        guard descriptor >= 0 else { return }
        Darwin.close(descriptor)
        descriptor = -1
    }
}
