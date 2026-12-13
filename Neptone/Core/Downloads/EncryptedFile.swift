import CryptoKit
import Foundation
import Synchronization

/// Downloads are stored encrypted with AES-256-GCM in independently authenticated chunks, so a
/// range read decrypts only the chunks it touches.
///
/// ## Layout (version 1, all integers big-endian)
///
///     offset  size  field
///     0       4     magic "NPTE"
///     4       1     version (1)
///     5       4     chunk size C (plaintext bytes per chunk, 4 KiB…4 MiB)
///     9       4     nonce prefix (random per file)
///     13      2     wrapped key length K
///     15      K     file key wrapped with the master key (AES key wrap, RFC 3394)
///     15+K    1     content type length T
///     16+K    T     content type (UTF-8 uniform type identifier)
///     H = 16+K+T    chunks…
///
/// Chunk `i` (0-based) starts at `H + i·(C+16)`: ciphertext (C bytes, fewer for the last
/// chunk) followed by a 16-byte tag. Nonce = prefix ‖ UInt64(i). AAD = header bytes ‖
/// UInt64(i) ‖ final flag (1 for the last chunk, else 0). Binding the header, index and final
/// flag into every tag detects tampering, reordering, splicing between files and truncation
/// (a file cut at a chunk boundary has no chunk that authenticates as final). The plaintext
/// length is derived from the file size; it is not stored.
enum EncryptedFileFormat {
    static let magic = Data("NPTE".utf8)
    static let version: UInt8 = 1
    static let tagSize = 16
    static let defaultChunkSize = 64 * 1_024
    static let chunkSizeRange = (4 * 1_024)...(4 * 1_024 * 1_024)

    enum FormatError: Error, Equatable {
        case badMagic
        case unsupportedVersion(UInt8)
        case malformedHeader
        case truncated
        case authenticationFailed(chunk: Int)
        case outOfRange
        case alreadyFinalized
        /// Content types must be 1–127 printable ASCII characters (a uniform type identifier).
        case invalidContentType
    }

    static func isValidContentType(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        return (1...127).contains(bytes.count) && bytes.allSatisfy { (0x21...0x7E).contains($0) }
    }

    struct Header: Equatable, Sendable {
        var chunkSize: Int
        var noncePrefix: Data
        var wrappedKey: Data
        var contentType: String

        var encoded: Data {
            var data = EncryptedFileFormat.magic
            data.append(EncryptedFileFormat.version)
            data.append(UInt32(chunkSize).bigEndianData)
            data.append(noncePrefix)
            data.append(UInt16(wrappedKey.count).bigEndianData)
            data.append(wrappedKey)
            // Validated at write time (`isValidContentType`), so this never truncates.
            let type = Data(contentType.utf8.prefix(127))
            data.append(UInt8(type.count))
            data.append(type)
            return data
        }

        static func decode(from handle: FileHandle) throws -> Header {
            try handle.seek(toOffset: 0)
            guard let fixed = try handle.read(upToCount: 15), fixed.count == 15 else { throw FormatError.malformedHeader }
            guard fixed.prefix(4) == EncryptedFileFormat.magic else { throw FormatError.badMagic }
            let version = fixed[fixed.startIndex + 4]
            guard version == EncryptedFileFormat.version else { throw FormatError.unsupportedVersion(version) }
            let chunkSize = Int(UInt32(bigEndian: fixed.subdata(in: 5..<9)))
            guard EncryptedFileFormat.chunkSizeRange.contains(chunkSize) else { throw FormatError.malformedHeader }
            let prefix = fixed.subdata(in: 9..<13)
            let keyLength = Int(UInt16(bigEndian: fixed.subdata(in: 13..<15)))
            guard keyLength > 0, keyLength <= 128,
                  let key = try handle.read(upToCount: keyLength), key.count == keyLength,
                  let typeLengthByte = try handle.read(upToCount: 1), typeLengthByte.count == 1 else {
                throw FormatError.malformedHeader
            }
            let typeLength = Int(typeLengthByte[typeLengthByte.startIndex])
            let typeData = typeLength == 0 ? Data() : (try handle.read(upToCount: typeLength) ?? Data())
            guard typeData.count == typeLength, let type = String(data: typeData, encoding: .utf8) else {
                throw FormatError.malformedHeader
            }
            return Header(chunkSize: chunkSize, noncePrefix: prefix, wrappedKey: key, contentType: type)
        }
    }

    static func nonce(prefix: Data, index: Int) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: prefix + UInt64(index).bigEndianData)
    }

    static func aad(header: Data, index: Int, isFinal: Bool) -> Data {
        header + UInt64(index).bigEndianData + Data([isFinal ? 1 : 0])
    }
}

/// Wraps per-file keys with the device master key held in the Keychain.
struct DownloadKeyring: Sendable {
    static let masterKeyAccount = "downloads.master-key"
    let secrets: any SecretStore

    enum KeyringError: Error, Equatable {
        /// The master key is gone (erased, or the Keychain was reset): existing downloads can
        /// never be decrypted again and must be fetched anew.
        case missingMasterKey
    }

    /// The master key. Stored as a Keychain item that is
    /// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and not synchronizable (see
    /// `KeychainSecretStore`), so downloads are unreadable on any other device or backup.
    ///
    /// Only the write path may create it. A read path that silently created a fresh key would
    /// turn "key lost" into an opaque authentication failure.
    func masterKey(createIfMissing: Bool) throws -> SymmetricKey {
        if let data = try secrets.data(for: Self.masterKeyAccount), data.count == 32 {
            return SymmetricKey(data: data)
        }
        guard createIfMissing else { throw KeyringError.missingMasterKey }
        let key = SymmetricKey(size: .bits256)
        try secrets.set(key.withUnsafeBytes { Data($0) }, for: Self.masterKeyAccount)
        return key
    }

    func hasMasterKey() -> Bool {
        ((try? secrets.data(for: Self.masterKeyAccount))??.count ?? 0) == 32
    }

    func wrap(_ fileKey: SymmetricKey) throws -> Data {
        try AES.KeyWrap.wrap(fileKey, using: masterKey(createIfMissing: true))
    }

    func unwrap(_ wrapped: Data) throws -> SymmetricKey {
        try AES.KeyWrap.unwrap(wrapped, using: masterKey(createIfMissing: false))
    }

    /// Forgets the master key, making every existing download permanently unreadable.
    func destroyMasterKey() throws {
        try secrets.set(nil, for: Self.masterKeyAccount)
    }
}

/// Streams plaintext into an encrypted file. Supports resuming an interrupted file from its
/// last complete chunk, and recognises a file that was already finished.
final class EncryptedFileWriter {
    let url: URL
    let header: EncryptedFileFormat.Header
    private let headerData: Data
    private let key: SymmetricKey
    private let handle: FileHandle
    private var buffer = Data()
    private var nextIndex: Int
    private var finalized: Bool

    /// Plaintext bytes durably written in complete chunks (the resume offset).
    private(set) var durableLength: Int64

    /// True once a chunk sealed as final exists. Nothing may be appended after it: a file whose
    /// length is an exact multiple of the chunk size ends in a *full* final chunk, and writing
    /// another chunk would make that one non-final and the file unreadable.
    var isFinalized: Bool { finalized }

    /// Starts a new file, replacing anything at `url`.
    static func create(at url: URL, keyring: DownloadKeyring, contentType: String,
                       chunkSize: Int = EncryptedFileFormat.defaultChunkSize) throws -> EncryptedFileWriter {
        guard EncryptedFileFormat.isValidContentType(contentType) else {
            throw EncryptedFileFormat.FormatError.invalidContentType
        }
        guard EncryptedFileFormat.chunkSizeRange.contains(chunkSize) else { throw EncryptedFileFormat.FormatError.malformedHeader }
        let fileKey = SymmetricKey(size: .bits256)
        var prefix = Data(count: 4)
        prefix.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 4, $0.baseAddress!) }
        let header = EncryptedFileFormat.Header(
            chunkSize: chunkSize, noncePrefix: prefix, wrappedKey: try keyring.wrap(fileKey), contentType: contentType
        )
        FileManager.default.createFile(atPath: url.path, contents: header.encoded,
                                       attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return try EncryptedFileWriter(url: url, header: header, key: fileKey, completeChunks: 0, keepBytes: nil, finalized: false)
    }

    /// Reopens an interrupted file.
    ///
    /// If the file already ends in a chunk that authenticates as final (the transfer finished
    /// but the app stopped before verification) the writer comes back finalized and the caller
    /// should go straight to verification. Otherwise any incomplete trailing chunk is dropped
    /// and writing continues from `durableLength`.
    static func resume(at url: URL, keyring: DownloadKeyring) throws -> EncryptedFileWriter {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let header = try EncryptedFileFormat.Header.decode(from: handle)
        let headerData = header.encoded
        let key = try keyring.unwrap(header.wrappedKey)
        let size = Int64(try handle.seekToEnd())
        let payload = size - Int64(headerData.count)
        guard payload >= 0 else { throw EncryptedFileFormat.FormatError.truncated }
        let stride = Int64(header.chunkSize + EncryptedFileFormat.tagSize)
        let complete = Int(payload / stride)
        let remainder = payload % stride

        func opensAsFinal(index: Int, length: Int64) -> Bool {
            guard length >= Int64(EncryptedFileFormat.tagSize),
                  (try? handle.seek(toOffset: UInt64(headerData.count) + UInt64(index) * UInt64(stride))) != nil,
                  let sealed = try? handle.read(upToCount: Int(length)), sealed.count == Int(length),
                  let nonce = try? EncryptedFileFormat.nonce(prefix: header.noncePrefix, index: index),
                  let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: sealed.dropLast(EncryptedFileFormat.tagSize),
                                                   tag: sealed.suffix(EncryptedFileFormat.tagSize))
            else { return false }
            return (try? AES.GCM.open(box, using: key,
                                      authenticating: EncryptedFileFormat.aad(header: headerData, index: index, isFinal: true))) != nil
        }

        if remainder > 0, opensAsFinal(index: complete, length: remainder) {
            // A short final chunk: finished file of non-multiple length.
            return try EncryptedFileWriter(url: url, header: header, key: key, completeChunks: complete,
                                           keepBytes: remainder - Int64(EncryptedFileFormat.tagSize), finalized: true)
        }
        if remainder == 0, complete > 0, opensAsFinal(index: complete - 1, length: stride) {
            // A full final chunk: finished file whose length is an exact multiple.
            return try EncryptedFileWriter(url: url, header: header, key: key, completeChunks: complete,
                                           keepBytes: nil, finalized: true)
        }
        return try EncryptedFileWriter(url: url, header: header, key: key, completeChunks: complete, keepBytes: nil, finalized: false)
    }

    /// `keepBytes` keeps a trailing short final chunk of that plaintext length in place.
    private init(url: URL, header: EncryptedFileFormat.Header, key: SymmetricKey, completeChunks: Int,
                 keepBytes: Int64?, finalized: Bool) throws {
        self.url = url
        self.header = header
        self.key = key
        self.finalized = finalized
        headerData = header.encoded
        nextIndex = completeChunks
        durableLength = Int64(completeChunks) * Int64(header.chunkSize) + (keepBytes ?? 0)
        handle = try FileHandle(forUpdating: url)
        var end = UInt64(headerData.count) + UInt64(completeChunks) * UInt64(header.chunkSize + EncryptedFileFormat.tagSize)
        if let keepBytes { end += UInt64(keepBytes) + UInt64(EncryptedFileFormat.tagSize) }
        if !finalized { try handle.truncate(atOffset: end) }
        try handle.seek(toOffset: end)
        if finalized { try handle.close() }
    }

    deinit {
        if !finalized { try? handle.close() }
    }

    func append(_ data: Data) throws {
        guard !finalized else { throw EncryptedFileFormat.FormatError.alreadyFinalized }
        buffer.append(data)
        // Keep at least one byte back: only `finish()` knows which chunk is final.
        while buffer.count > header.chunkSize {
            let chunk = buffer.prefix(header.chunkSize)
            try writeChunk(Data(chunk), isFinal: false)
            buffer.removeFirst(header.chunkSize)
        }
    }

    /// Writes the final chunk and syncs the file.
    func finish() throws {
        guard !finalized else { throw EncryptedFileFormat.FormatError.alreadyFinalized }
        try writeChunk(buffer, isFinal: true)
        buffer.removeAll()
        finalized = true
        try handle.synchronize()
        try handle.close()
    }

    /// Flushes complete chunks to disk; returns the durable plaintext length.
    @discardableResult
    func synchronize() throws -> Int64 {
        if !finalized { try handle.synchronize() }
        return durableLength
    }

    private func writeChunk(_ plaintext: Data, isFinal: Bool) throws {
        let sealed = try AES.GCM.seal(
            plaintext, using: key,
            nonce: EncryptedFileFormat.nonce(prefix: header.noncePrefix, index: nextIndex),
            authenticating: EncryptedFileFormat.aad(header: headerData, index: nextIndex, isFinal: isFinal)
        )
        try handle.write(contentsOf: sealed.ciphertext + sealed.tag)
        nextIndex += 1
        durableLength += Int64(plaintext.count)
    }
}

/// Random-access decryption of a finished encrypted file.
final class EncryptedFileReader: @unchecked Sendable {
    let header: EncryptedFileFormat.Header
    let plaintextLength: Int64
    private let headerData: Data
    private let key: SymmetricKey
    private let handle: FileHandle
    private let chunkCount: Int
    private let lock = NSLock()
    /// Recently decrypted chunks, most recent last. AVFoundation tends to re-read around the
    /// play head and seek target, so a few chunks avoid decrypting the same bytes repeatedly.
    private var cachedChunks: [(index: Int, data: Data)] = []
    private static let cacheCapacity = 4

    init(url: URL, keyring: DownloadKeyring) throws {
        handle = try FileHandle(forReadingFrom: url)
        header = try EncryptedFileFormat.Header.decode(from: handle)
        headerData = header.encoded
        key = try keyring.unwrap(header.wrappedKey)
        let size = Int64(try handle.seekToEnd())
        let payload = size - Int64(headerData.count)
        let stride = Int64(header.chunkSize + EncryptedFileFormat.tagSize)
        guard payload >= Int64(EncryptedFileFormat.tagSize) else { throw EncryptedFileFormat.FormatError.truncated }
        let count = Int((payload + stride - 1) / stride)
        let lastCipher = payload - Int64(count - 1) * stride - Int64(EncryptedFileFormat.tagSize)
        guard lastCipher >= 0 else { throw EncryptedFileFormat.FormatError.truncated }
        chunkCount = count
        plaintextLength = Int64(count - 1) * Int64(header.chunkSize) + lastCipher
    }

    deinit {
        try? handle.close()
    }

    /// Decrypts exactly the plaintext bytes in `range`, touching only the chunks it spans.
    func read(_ range: Range<Int64>) throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= plaintextLength else { throw EncryptedFileFormat.FormatError.outOfRange }
        guard !range.isEmpty else { return Data() }
        let chunkSize = Int64(header.chunkSize)
        let first = Int(range.lowerBound / chunkSize)
        let last = Int((range.upperBound - 1) / chunkSize)
        var result = Data(capacity: range.count)
        for index in first...last {
            let chunk = try decryptChunk(index)
            let chunkStart = Int64(index) * chunkSize
            let lower = Int(max(range.lowerBound, chunkStart) - chunkStart)
            let upper = Int(min(range.upperBound, chunkStart + Int64(chunk.count)) - chunkStart)
            result.append(chunk.subdata(in: lower..<upper))
        }
        return result
    }

    /// SHA-256 of the whole plaintext, authenticating every chunk on the way.
    func plaintextDigest() throws -> String {
        var hasher = SHA256()
        for index in 0..<chunkCount {
            hasher.update(data: try decryptChunk(index))
        }
        return "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func decryptChunk(_ index: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        if let hit = cachedChunks.firstIndex(where: { $0.index == index }) {
            let entry = cachedChunks.remove(at: hit)
            cachedChunks.append(entry)
            return entry.data
        }
        let stride = UInt64(header.chunkSize + EncryptedFileFormat.tagSize)
        try handle.seek(toOffset: UInt64(headerData.count) + UInt64(index) * stride)
        guard let sealed = try handle.read(upToCount: Int(stride)), sealed.count >= EncryptedFileFormat.tagSize else {
            throw EncryptedFileFormat.FormatError.truncated
        }
        let isFinal = index == chunkCount - 1
        do {
            let box = try AES.GCM.SealedBox(
                nonce: EncryptedFileFormat.nonce(prefix: header.noncePrefix, index: index),
                ciphertext: sealed.dropLast(EncryptedFileFormat.tagSize),
                tag: sealed.suffix(EncryptedFileFormat.tagSize)
            )
            let plaintext = try AES.GCM.open(box, using: key,
                                             authenticating: EncryptedFileFormat.aad(header: headerData, index: index, isFinal: isFinal))
            cachedChunks.append((index, plaintext))
            if cachedChunks.count > Self.cacheCapacity { cachedChunks.removeFirst() }
            return plaintext
        } catch {
            throw EncryptedFileFormat.FormatError.authenticationFailed(chunk: index)
        }
    }
}

/// Serves a finished download to the resource loader, decrypting on demand.
///
/// One reader (one key unwrap, one open file, one chunk cache) is shared by every range
/// request for the asset; it is opened on first use.
final class EncryptedFileByteSource: ByteSource {
    let url: URL
    let keyring: DownloadKeyring
    private let reader = Mutex<EncryptedFileReader?>(nil)

    init(url: URL, keyring: DownloadKeyring) {
        self.url = url
        self.keyring = keyring
    }

    func sharedReader() throws -> EncryptedFileReader {
        try reader.withLock { current in
            if let current { return current }
            let opened = try EncryptedFileReader(url: url, keyring: keyring)
            current = opened
            return opened
        }
    }

    func contentInfo() async throws -> MediaContentInfo {
        let reader = try sharedReader()
        return MediaContentInfo(length: reader.plaintextLength, contentType: reader.header.contentType)
    }

    func read(_ range: Range<Int64>) async throws -> Data {
        try sharedReader().read(range)
    }
}

extension FixedWidthInteger {
    var bigEndianData: Data { withUnsafeBytes(of: bigEndian) { Data($0) } }

    init(bigEndian data: Data) {
        var value: Self = 0
        for byte in data { value = value << 8 | Self(byte) }
        self = value
    }
}
