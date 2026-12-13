@preconcurrency import AVFoundation
import Foundation

/// Answers AVFoundation's byte-range requests for one asset from a `ByteSource`.
///
/// The asset gets a private `neptone-media://` URL, so AVFoundation must ask this delegate for
/// every byte: nothing reaches the network except through the injected provider. Large
/// requests (AVFoundation often asks for "everything to the end") are served in bounded slices
/// so a seek can cancel the remainder and start a new request at the new offset.
final class ResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "neptone-media"

    let source: any ByteSource
    let sliceSize: Int64
    /// Callbacks and responses all happen on this serial queue.
    let queue = DispatchQueue(label: "com.brendonstanley.Neptone.resource-loader")
    // Mutated only on `queue`.
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var cachedInfo: MediaContentInfo?

    init(source: any ByteSource, sliceSize: Int64 = 256 * 1_024) {
        self.source = source
        self.sliceSize = sliceSize
    }

    /// Builds an asset whose bytes come only from this loader. The caller must keep the loader
    /// alive as long as the asset (AVFoundation holds its delegate weakly).
    func makeAsset(identifier: String) -> AVURLAsset {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = "asset"
        components.path = "/" + identifier.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let asset = AVURLAsset(url: components.url!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    // MARK: AVAssetResourceLoaderDelegate

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard loadingRequest.request.url?.scheme == Self.scheme else { return false }
        let request = UncheckedRequest(loadingRequest)
        let id = ObjectIdentifier(loadingRequest)
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            await self.serve(request)
            self.queue.async { [weak self] in self?.tasks[id] = nil }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        tasks.removeValue(forKey: ObjectIdentifier(loadingRequest))?.cancel()
    }

    // MARK: Serving

    private func serve(_ box: UncheckedRequest) async {
        do {
            let info = try await contentInfo()
            let (wantsInfo, dataRequest) = await onQueue { (box.request.contentInformationRequest != nil, box.request.dataRequest) }
            if wantsInfo {
                await onQueue {
                    guard let infoRequest = box.request.contentInformationRequest else { return }
                    infoRequest.contentType = info.contentType
                    infoRequest.contentLength = info.length
                    infoRequest.isByteRangeAccessSupported = info.isByteRangeAccessSupported
                }
            }
            if let dataRequest {
                let (offset, length, toEnd) = await onQueue {
                    (dataRequest.currentOffset != 0 ? dataRequest.currentOffset : dataRequest.requestedOffset,
                     dataRequest.requestedLength, dataRequest.requestsAllDataToEndOfResource)
                }
                let requestedEnd = toEnd ? info.length : dataRequest.requestedOffset + Int64(length)
                for slice in ResourceLoaderPlan.slices(from: offset, to: requestedEnd, contentLength: info.length, sliceSize: sliceSize) {
                    try Task.checkCancellation()
                    let data = try await source.read(slice)
                    try Task.checkCancellation()
                    let cancelled = await onQueue { () -> Bool in
                        guard !box.request.isCancelled else { return true }
                        dataRequest.respond(with: data)
                        return false
                    }
                    if cancelled { return }
                }
            }
            await onQueue { if !box.request.isCancelled { box.request.finishLoading() } }
        } catch is CancellationError {
            return
        } catch {
            await onQueue { if !box.request.isCancelled { box.request.finishLoading(with: error) } }
        }
    }

    private func contentInfo() async throws -> MediaContentInfo {
        if let cached = await onQueue({ self.cachedInfo }) { return cached }
        let info = try await source.contentInfo()
        await onQueue { self.cachedInfo = info }
        return info
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }
}

/// AVFoundation's loading requests aren't `Sendable`; every touch of one goes through the
/// loader's serial queue.
private struct UncheckedRequest: @unchecked Sendable {
    let request: AVAssetResourceLoadingRequest
    init(_ request: AVAssetResourceLoadingRequest) { self.request = request }
}

/// Pure range arithmetic for the loader, kept separate so it can be tested exhaustively.
enum ResourceLoaderPlan {
    /// Splits `[start, end)` (clamped to the content) into slices of at most `sliceSize`.
    static func slices(from start: Int64, to end: Int64, contentLength: Int64, sliceSize: Int64) -> [Range<Int64>] {
        let lower = max(0, min(start, contentLength))
        let upper = max(lower, min(end, contentLength))
        guard sliceSize > 0 else { return lower < upper ? [lower..<upper] : [] }
        return stride(from: lower, to: upper, by: Int(sliceSize)).map { offset in
            offset..<min(offset + sliceSize, upper)
        }
    }
}
