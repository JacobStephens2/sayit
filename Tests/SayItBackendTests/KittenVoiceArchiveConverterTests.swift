import Foundation
import Testing
@testable import SayItBackend

@Suite("Kitten voice archive conversion", .serialized)
struct KittenVoiceArchiveConverterTests {
    private func expectCorruptArchive(_ archive: Data) throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "SayItKittenVoices-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        try archive.write(to: directory.appending(path: "voices.npz"))
        let error = #expect(throws: (any Error).self) {
            try KittenVoiceArchiveConverter.prepareVoices(in: directory)
        }
        #expect(error?.localizedDescription == "The Kitten voice archive is corrupt.")
        let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(remaining == ["voices.npz"])
    }

    @Test("ZIP64 sizes must fit inside the declared extra field")
    func rejectsIncompleteSizeField() throws {
        var extra = Data()
        append(UInt16(1), to: &extra)
        append(UInt16(8), to: &extra)
        append(UInt64(0), to: &extra)
        // Padding outside the size field is not a second size.
        append(UInt64(0), to: &extra)
        try expectCorruptArchive(
            makeStoredZIP(name: "empty.txt", contents: Data(), extra: extra)
        )
    }

    @Test("Stored entries cannot extend beyond the end of the archive")
    func rejectsTruncatedEntries() throws {
        let entry = makeStoredZIP(name: "sample.npy", contents: Data([0]))
        try expectCorruptArchive(Data(entry.dropLast()))
        try expectCorruptArchive(
            makeStoredZIP(name: "sample.npy", contents: Data(), extra: zip64Sizes(1))
        )
    }

    @Test("Stored NPZ voices are converted to safetensors", arguments: [false, true])
    func convertsStoredNPZ(zip64: Bool) throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "SayItKittenVoices-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        let entryName = "expr-voice-2-f.npy"
        let npy = makeNPY(values: [0.25, -0.5, 1])
        let extra = zip64 ? zip64Sizes(npy.count) : Data()
        try makeStoredZIP(name: entryName, contents: npy, extra: extra).write(
            to: directory.appending(path: "voices.npz")
        )

        try KittenVoiceArchiveConverter.prepareVoices(in: directory)
        let converted = directory.appending(path: "voices.safetensors")
        let size = try #require(
            converted.resourceValues(forKeys: [.fileSizeKey]).fileSize
        )
        #expect(size > 0)

        try KittenVoiceArchiveConverter.prepareVoices(in: directory)
        #expect(
            try converted.resourceValues(forKeys: [.fileSizeKey]).fileSize
                == size
        )
    }

    private func makeNPY(values: [Float]) -> Data {
        var header = "{'descr': '<f4', 'fortran_order': False, "
            + "'shape': (\(values.count),), }"
        let prefixSize = 10
        let padding = (16 - (prefixSize + header.utf8.count + 1) % 16) % 16
        header += String(repeating: " ", count: padding) + "\n"

        var result = Data([0x93, 0x4e, 0x55, 0x4d, 0x50, 0x59, 1, 0])
        append(UInt16(header.utf8.count), to: &result)
        result.append(contentsOf: header.utf8)
        for value in values {
            append(value.bitPattern, to: &result)
        }
        return result
    }

    private func zip64Sizes(_ size: Int) -> Data {
        var extra = Data()
        append(UInt16(1), to: &extra)
        append(UInt16(16), to: &extra)
        append(UInt64(size), to: &extra)
        append(UInt64(size), to: &extra)
        return extra
    }

    private func makeStoredZIP(
        name: String,
        contents: Data,
        extra: Data = Data()
    ) -> Data {
        var result = Data()
        append(UInt32(0x0403_4b50), to: &result)
        append(UInt16(extra.isEmpty ? 20 : 45), to: &result)
        append(UInt16(0), to: &result)
        append(UInt16(0), to: &result)
        append(UInt16(0), to: &result)
        append(UInt16(0), to: &result)
        append(UInt32(0), to: &result)
        let size = extra.isEmpty ? UInt32(contents.count) : UInt32.max
        append(size, to: &result)
        append(size, to: &result)
        append(UInt16(name.utf8.count), to: &result)
        append(UInt16(extra.count), to: &result)
        result.append(contentsOf: name.utf8)
        result.append(extra)
        result.append(contentsOf: contents)
        return result
    }

    private func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) {
            data.append(contentsOf: $0)
        }
    }
}
