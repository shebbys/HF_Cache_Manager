import Darwin
import Foundation

enum CacheCopy {
    static func copy(_ source: URL, to destination: URL, progress: @escaping (Int) -> Void) throws {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let files = FileManager.default.enumerator(at: source, includingPropertiesForKeys: keys)
        var total: Int64 = 0
        while let file = files?.nextObject() as? URL {
            let values = try file.resourceValues(forKeys: Set(keys))
            if values.isRegularFile == true, values.isSymbolicLink != true {
                total += Int64(values.fileSize ?? 0)
            }
        }

        let context = Unmanaged.passRetained(Progress(total: total, report: progress))
        defer { context.release() }
        guard let state = copyfile_state_alloc() else {
            throw AppError("Could not start the filesystem copy.")
        }
        defer { copyfile_state_free(state) }

        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context.toOpaque()) == 0,
              copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self)) == 0 else {
            throw AppError("Could not track filesystem copy progress.")
        }

        progress(0)
        let flags = COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW | COPYFILE_CLONE
        guard copyfile(source.path, destination.path, state, copyfile_flags_t(flags)) == 0 else {
            let error = errno
            throw AppError("Could not copy \(source.lastPathComponent): \(String(cString: strerror(error)))")
        }
    }

    private final class Progress {
        let total: Int64
        let report: (Int) -> Void
        var completed: Int64 = 0
        var lastPercent = 0

        init(total: Int64, report: @escaping (Int) -> Void) {
            self.total = total
            self.report = report
        }

        func update(current: Int64 = 0) {
            guard total > 0 else { return }
            let percent = Int(min(99, 100 * Double(completed + current) / Double(total)))
            if percent > lastPercent {
                lastPercent = percent
                report(percent)
            }
        }
    }

    private static let callback: copyfile_callback_t = { kind, stage, state, source, _, opaque in
        guard let opaque else { return COPYFILE_CONTINUE }
        let progress = Unmanaged<Progress>.fromOpaque(opaque).takeUnretainedValue()
        if kind == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
            var copied: off_t = 0
            if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
                progress.update(current: copied)
            }
        } else if kind == COPYFILE_RECURSE_FILE, stage == COPYFILE_FINISH, let source {
            var info = stat()
            if lstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG {
                progress.completed += info.st_size
                progress.update()
            }
        } else if stage == COPYFILE_ERR {
            return COPYFILE_QUIT
        }
        return COPYFILE_CONTINUE
    }
}
