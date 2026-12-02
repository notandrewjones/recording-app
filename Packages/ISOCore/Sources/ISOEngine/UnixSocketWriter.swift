import Darwin
import Foundation

/// Blocking client socket for streaming raw media into ffmpeg.
///
/// Every write(2) is all or nothing. ffmpeg reads raw frames by size, so one byte sent twice shifts every
/// picture after it for the rest of the file. That happened on 2026-12-02: macOS can fail a large write with
/// `ENOBUFS` after the kernel has already delivered part of it, and write(2) then reports only the error, not
/// the count (XNU `fp_writev` keeps a partial count only for EINTR, ERESTART and EWOULDBLOCK). Retrying the
/// whole write sent the delivered part again. The recorded picture wrapped around by a fixed offset from the
/// first few frames on, while the preview, which never touches the socket, stayed clean.
///
/// XNU `sosend` sends a write as chains of at most 64 KB, and only a write that waits for room and then goes
/// out as one chain can fail without delivering anything. So each write is at most `chunkBytes`, and the
/// send low-water mark is set to the same size, which makes the kernel wait until the whole chunk fits
/// instead of sending part of it. An `ENOBUFS` then means nothing was sent, and the retry is exact.
final class UnixSocketWriter {
    enum WriteResult {
        case finished
        case peerClosed
        case cancelled
    }

    /// Bytes per write(2). Half of XNU's 64 KB send chain (`sosendmaxchain`), so one chunk is always one chain.
    static let chunkBytes = 32 * 1024

    private var descriptor: Int32 = -1
    private(set) var didConnect = false
    /// Writes retried after `ENOBUFS` or `EAGAIN`. Each is a moment the kernel had no buffers for this socket.
    private(set) var bufferRetries = 0
    /// The send low-water mark the kernel accepted, read back after connecting. Below `chunkBytes`, a write
    /// can be split into several sends again, and a retry after `ENOBUFS` is no longer exact.
    private(set) var lowWaterBytes: Int32 = 0

    deinit { close() }

    /// Retries until ffmpeg is listening or `shouldContinue` returns false.
    func connect(path: String, sendBufferBytes: Int32 = 8 * 1024 * 1024, shouldContinue: () -> Bool) -> Bool {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
        }

        while shouldContinue() {
            let candidate = socket(AF_UNIX, SOCK_STREAM, 0)
            guard candidate >= 0 else { return false }
            var noSignal: Int32 = 1
            setsockopt(candidate, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            var size = sendBufferBytes
            setsockopt(candidate, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))

            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(candidate, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if result == 0 {
                var lowWater = Int32(Self.chunkBytes)
                setsockopt(candidate, SOL_SOCKET, SO_SNDLOWAT, &lowWater, socklen_t(MemoryLayout<Int32>.size))
                var accepted: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                if getsockopt(candidate, SOL_SOCKET, SO_SNDLOWAT, &accepted, &length) == 0 {
                    lowWaterBytes = accepted
                }
                descriptor = candidate
                didConnect = true
                return true
            }
            Darwin.close(candidate)
            usleep(5_000)
        }
        return false
    }

    /// Writes everything in chunks of `chunkBytes`, retrying `ENOBUFS`, which macOS returns under memory
    /// pressure. It is not a failure, and with whole-chunk writes the retry resends nothing.
    func write(_ pointer: UnsafeRawPointer, count: Int, shouldContinue: () -> Bool) -> WriteResult {
        var offset = 0
        while offset < count {
            let length = min(Self.chunkBytes, count - offset)
            let written = Darwin.write(descriptor, pointer.advanced(by: offset), length)
            if written > 0 {
                offset += written
                continue
            }
            switch errno {
            case EINTR:
                continue
            case ENOBUFS, EAGAIN:
                bufferRetries += 1
                guard shouldContinue() else { return .cancelled }
                usleep(500)
            default:
                return .peerClosed
            }
        }
        return .finished
    }

    func close() {
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
    }
}
