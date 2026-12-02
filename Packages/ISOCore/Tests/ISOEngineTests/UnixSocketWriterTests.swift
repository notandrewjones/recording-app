import Darwin
import Foundation
import ISOCore
import Testing
@testable import ISOEngine

/// A listening Unix socket that reads everything one client sends, slowly enough that the writer fills the
/// socket buffer and has to wait, as it does while ffmpeg starts.
private final class SlowReader: @unchecked Sendable {
    let path: String
    private let listener: Int32
    private var received = Data()
    private let done = DispatchSemaphore(value: 0)

    init() throws {
        path = NSTemporaryDirectory() + "usw-\(UInt32.random(in: 0...UInt32.max)).sock"
        unlink(path)
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 1) == 0 else { throw POSIXError(.EADDRINUSE) }
        Thread.detachNewThread { [self] in
            let client = accept(listener, nil, nil)
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: 100_000, alignment: 16)
            defer { buffer.deallocate() }
            var reads = 0
            while true {
                let count = read(client, buffer, 100_000)
                if count <= 0 { break }
                received.append(buffer.assumingMemoryBound(to: UInt8.self), count: count)
                reads += 1
                if reads % 64 == 0 { usleep(1_000) }
            }
            close(client)
            done.signal()
        }
    }

    func waitForAll() -> Data {
        done.wait()
        close(listener)
        unlink(path)
        return received
    }
}

@Suite struct UnixSocketWriterTests {
    @Test func everyWriteIsOneSendTheKernelWaitsRoomFor() throws {
        let reader = try SlowReader()
        let writer = UnixSocketWriter()
        #expect(writer.connect(path: reader.path, shouldContinue: { true }))
        // Below this, a write can go out as several sends, and a retry after ENOBUFS would resend some of it.
        #expect(Int(writer.lowWaterBytes) >= UnixSocketWriter.chunkBytes)
        writer.close()
        _ = reader.waitForAll()
    }

    @Test func framesArriveByteForByteThroughAFullSocket() throws {
        // Three 1080p v210 frames, each byte numbered, through a socket smaller than one frame.
        let frameBytes = VideoFormat.hd1080p5994.frameBytes
        let frames = 3
        let source = UnsafeMutableRawBufferPointer.allocate(byteCount: frameBytes * frames, alignment: 64)
        defer { source.deallocate() }
        for index in 0..<source.count { source[index] = UInt8(truncatingIfNeeded: index &* 2654435761 >> 7) }

        let reader = try SlowReader()
        let writer = UnixSocketWriter()
        #expect(writer.connect(path: reader.path, sendBufferBytes: 256 * 1024, shouldContinue: { true }))
        for frame in 0..<frames {
            let result = writer.write(UnsafeRawPointer(source.baseAddress!).advanced(by: frame * frameBytes), count: frameBytes, shouldContinue: { true })
            #expect(result == .finished)
        }
        writer.close()
        let received = reader.waitForAll()

        #expect(received.count == frameBytes * frames)
        #expect(received.elementsEqual(UnsafeRawBufferPointer(source)))
    }
}
