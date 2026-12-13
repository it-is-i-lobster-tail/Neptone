import CryptoKit
import Foundation
import Security
import Testing
@testable import Neptone

@Suite("Encrypted file format")
struct EncryptedFileTests {
    let keyring = DownloadKeyring(secrets: InMemorySecretStore())
    let directory = DownloadFixtures.temporaryDirectory()

    func write(_ data: Data, chunkSize: Int = 4_096, pieces: Int = 1_000) throws -> URL {
        let url = directory.appending(path: UUID().uuidString)
        let writer = try EncryptedFileWriter.create(at: url, keyring: keyring, contentType: "public.mp3", chunkSize: chunkSize)
        var offset = 0
        while offset < data.count {
            let end = min(offset + pieces, data.count)
            try writer.append(data.subdata(in: offset..<end))
            offset = end
        }
        try writer.finish()
        return url
    }

    @Test(arguments: [0, 1, 4_095, 4_096, 4_097, 12_288, 50_001])
    func roundTripsAnySize(size: Int) throws {
        let data = DownloadFixtures.bytes(size)
        let url = try write(data)
        let reader = try EncryptedFileReader(url: url, keyring: keyring)
        #expect(reader.plaintextLength == Int64(size))
        #expect(try reader.read(0..<Int64(size)) == data)
        #expect(try reader.plaintextDigest() == ContentDigest.sha256(data))
        #expect(reader.header.contentType == "public.mp3")
    }

    @Test func randomRangeReadsMatchPlaintext() throws {
        let data = DownloadFixtures.bytes(40_000)
        let reader = try EncryptedFileReader(url: write(data), keyring: keyring)
        var generator = SeededGenerator(seed: 3)
        for _ in 0..<200 {
            let lower = Int.random(in: 0..<data.count, using: &generator)
            let upper = Int.random(in: lower...data.count, using: &generator)
            #expect(try reader.read(Int64(lower)..<Int64(upper)) == data.subdata(in: lower..<upper))
        }
        #expect(throws: EncryptedFileFormat.FormatError.outOfRange) { try reader.read(0..<40_001) }
    }

    @Test func ciphertextDoesNotContainPlaintext() throws {
        let data = Data(repeating: 0x41, count: 20_000)
        let raw = try Data(contentsOf: write(data))
        #expect(raw.range(of: Data(repeating: 0x41, count: 64)) == nil)
        #expect(raw.prefix(4) == Data("NPTE".utf8))
    }

    @Test func detectsTampering() throws {
        let url = try write(DownloadFixtures.bytes(10_000))
        var raw = try Data(contentsOf: url)
        raw[raw.count - 100] ^= 0x01
        try raw.write(to: url)
        let reader = try EncryptedFileReader(url: url, keyring: keyring)
        #expect(throws: EncryptedFileFormat.FormatError.authenticationFailed(chunk: 2)) { try reader.read(9_000..<9_100) }
        #expect(try reader.read(0..<100).count == 100, "untouched chunks still decrypt")
    }

    @Test func detectsTruncationAtAChunkBoundary() throws {
        let url = try write(DownloadFixtures.bytes(12_000))
        let reader = try EncryptedFileReader(url: url, keyring: keyring)
        let headerSize = reader.header.encoded.count
        let raw = try Data(contentsOf: url)
        try raw.prefix(headerSize + 2 * (4_096 + 16)).write(to: url)
        let truncated = try EncryptedFileReader(url: url, keyring: keyring)
        #expect(truncated.plaintextLength == 8_192)
        #expect(throws: EncryptedFileFormat.FormatError.authenticationFailed(chunk: 1)) { try truncated.read(4_096..<8_192) }
    }

    @Test func detectsReorderedChunks() throws {
        let url = try write(DownloadFixtures.bytes(12_288))
        let headerSize = try EncryptedFileReader(url: url, keyring: keyring).header.encoded.count
        var raw = try Data(contentsOf: url)
        let stride = 4_096 + 16
        let first = raw.subdata(in: headerSize..<headerSize + stride)
        let second = raw.subdata(in: headerSize + stride..<headerSize + 2 * stride)
        raw.replaceSubrange(headerSize..<headerSize + 2 * stride, with: second + first)
        try raw.write(to: url)
        let reader = try EncryptedFileReader(url: url, keyring: keyring)
        #expect(throws: EncryptedFileFormat.FormatError.authenticationFailed(chunk: 0)) { try reader.read(0..<10) }
    }

    @Test func unreadableWithAnotherMasterKey() throws {
        let url = try write(DownloadFixtures.bytes(5_000))
        let other = DownloadKeyring(secrets: InMemorySecretStore())
        #expect(throws: (any Error).self) { try EncryptedFileReader(url: url, keyring: other) }
        try keyring.destroyMasterKey()
        #expect(throws: (any Error).self) { try EncryptedFileReader(url: url, keyring: keyring) }
    }

    @Test func eachFileHasItsOwnKeyAndNonce() throws {
        let data = DownloadFixtures.bytes(5_000)
        let a = try EncryptedFileReader(url: write(data), keyring: keyring).header
        let b = try EncryptedFileReader(url: write(data), keyring: keyring).header
        #expect(a.wrappedKey != b.wrappedKey)
        #expect(a.noncePrefix != b.noncePrefix || a.wrappedKey != b.wrappedKey)
    }

    @Test func resumeContinuesFromLastCompleteChunk() throws {
        let data = DownloadFixtures.bytes(20_000)
        let url = directory.appending(path: "partial")
        let writer = try EncryptedFileWriter.create(at: url, keyring: keyring, contentType: "public.mp3", chunkSize: 4_096)
        try writer.append(data.prefix(10_000))
        #expect(try writer.synchronize() == 8_192)
        // Simulate a crash: drop the writer without finishing, plus some garbage at the end.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 9, count: 100))
        try handle.close()

        let resumed = try EncryptedFileWriter.resume(at: url, keyring: keyring)
        #expect(resumed.durableLength == 8_192)
        try resumed.append(data.suffix(from: 8_192))
        try resumed.finish()
        let reader = try EncryptedFileReader(url: url, keyring: keyring)
        #expect(try reader.read(0..<20_000) == data)
    }

    @Test func rejectsForeignFiles() throws {
        let url = directory.appending(path: "plain.m4a")
        try Data("not encrypted at all".utf8).write(to: url)
        #expect(throws: EncryptedFileFormat.FormatError.badMagic) { try EncryptedFileReader(url: url, keyring: keyring) }
    }

    @Test func masterKeyIsCreatedOnceAndReused() throws {
        let secrets = InMemorySecretStore()
        let keyring = DownloadKeyring(secrets: secrets)
        let first = try keyring.masterKey(createIfMissing: true).withUnsafeBytes { Data($0) }
        let second = try keyring.masterKey(createIfMissing: true).withUnsafeBytes { Data($0) }
        #expect(first == second)
        #expect(first.count == 32)
        #expect(try secrets.data(for: DownloadKeyring.masterKeyAccount) == first)
    }

    @Test func keychainItemsAreDeviceBoundAndNotSynchronized() throws {
        let store = KeychainSecretStore(service: "com.brendonstanley.Neptone.tests.\(UUID().uuidString)")
        try store.set(Data([1, 2, 3]), for: "probe")
        defer { try? store.set(nil, for: "probe") }
        #expect(try store.data(for: "probe") == Data([1, 2, 3]))

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: store.service,
            kSecAttrAccount as String: "probe",
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        #expect(SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess)
        let attributes = try #require(result as? [String: Any])
        #expect(attributes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #expect((attributes[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue != true)

        try store.set(nil, for: "probe")
        #expect(try store.data(for: "probe") == nil)
    }
}
