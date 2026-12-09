import Foundation

/// Rewrites the length fields of a WAV the process never got to close.
///
/// `AVAudioFile` writes the RIFF and `data` sizes only when it closes, so a
/// recording cut off by a crash or a force-quit has every sample on disk behind
/// a header that says there are none. Read as-is it is an empty file — and an
/// empty piece used to fail the whole meeting's transcription, throwing away the
/// half hour before it along with the second that was lost.
///
/// The samples are all there; only the bookkeeping is wrong. So the sizes are
/// recomputed from the file's length on disk, which is the one figure a crash
/// cannot leave stale.
enum WAVHeaderRepair {
    /// Fixes the header in place when it disagrees with the file's length.
    ///
    /// Returns true if the file was rewritten. A file that is not a WAV this
    /// understands is left exactly as it was: guessing at someone else's layout
    /// is how a recoverable file becomes an unrecoverable one.
    @discardableResult
    static func repairIfNeeded(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forUpdating: url) else { return false }
        defer { try? handle.close() }

        guard let fileLength = try? handle.seekToEnd(), fileLength >= 12, fileLength <= UInt64(UInt32.max) else {
            return false
        }
        try? handle.seek(toOffset: 0)
        guard let header = try? handle.read(upToCount: 12),
              header.count == 12,
              header.prefix(4) == Data("RIFF".utf8),
              header[8..<12] == Data("WAVE".utf8)
        else { return false }

        guard let layout = locateData(in: handle, fileLength: fileLength) else { return false }

        let available = fileLength - layout.dataStart
        // Whole frames only: a crash can land mid-sample, and a trailing
        // half-frame would shift every later read by a byte.
        let dataSize = UInt32(available - available % UInt64(max(layout.blockAlign, 1)))
        let riffSize = UInt32(fileLength - 8)

        guard layout.declaredDataSize != dataSize || layout.declaredRIFFSize(handle) != riffSize else {
            return false
        }

        do {
            try handle.seek(toOffset: 4)
            try handle.write(contentsOf: littleEndian(riffSize))
            try handle.seek(toOffset: layout.dataStart - 4)
            try handle.write(contentsOf: littleEndian(dataSize))
            try handle.synchronize()
        } catch {
            Log.storage.error("could not repair WAV header of \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }

        Log.storage.notice("""
            repaired WAV header of \(url.lastPathComponent, privacy: .public): \
            \(layout.declaredDataSize, privacy: .public) -> \(dataSize, privacy: .public) bytes
            """)
        return true
    }

    private struct Layout {
        /// Offset of the first sample byte.
        let dataStart: UInt64
        let declaredDataSize: UInt32
        let blockAlign: UInt16

        func declaredRIFFSize(_ handle: FileHandle) -> UInt32? {
            try? handle.seek(toOffset: 4)
            guard let bytes = try? handle.read(upToCount: 4), bytes.count == 4 else { return nil }
            return readUInt32(bytes, at: 0)
        }
    }

    /// Walks the chunk list to the `data` chunk, noting the frame size from
    /// `fmt ` on the way. AVAudioFile pads with `JUNK` and `FLLR` chunks, so
    /// the samples do not sit at the textbook offset of 44.
    private static func locateData(in handle: FileHandle, fileLength: UInt64) -> Layout? {
        var offset: UInt64 = 12
        var blockAlign: UInt16 = 0

        while offset + 8 <= fileLength {
            try? handle.seek(toOffset: offset)
            guard let chunkHeader = try? handle.read(upToCount: 8), chunkHeader.count == 8 else { return nil }
            let id = String(decoding: chunkHeader.prefix(4), as: UTF8.self)
            let size = readUInt32(chunkHeader, at: 4)
            let body = offset + 8

            if id == "data" {
                return Layout(dataStart: body, declaredDataSize: size, blockAlign: blockAlign)
            }
            if id == "fmt ", let fmt = try? handle.read(upToCount: 16), fmt.count >= 14 {
                blockAlign = UInt16(fmt[fmt.startIndex + 12]) | UInt16(fmt[fmt.startIndex + 13]) << 8
            }
            // Chunks are word-aligned; an odd size carries a pad byte.
            offset = body + UInt64(size) + UInt64(size % 2)
        }
        return nil
    }

    private static func readUInt32(_ data: Data, at index: Int) -> UInt32 {
        let start = data.startIndex + index
        return UInt32(data[start])
            | UInt32(data[start + 1]) << 8
            | UInt32(data[start + 2]) << 16
            | UInt32(data[start + 3]) << 24
    }

    private static func littleEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}
