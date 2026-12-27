import Foundation
import CoreImage
import ImageIO
import SwiftUI

enum ImageDataLoadResult: Sendable {
    case success(Data)
    case failure(ArtworkLoadFailure)
    case deferred
}

actor ArtworkLoadConcurrencyLimiter {
    static let shared = ArtworkLoadConcurrencyLimiter(maximumConcurrentLoads: 6)

    private let maximumConcurrentLoads: Int
    private var activeLoads = 0
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var waiters: [Waiter] = []

    init(maximumConcurrentLoads: Int) {
        self.maximumConcurrentLoads = max(maximumConcurrentLoads, 1)
    }

    func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        guard await acquire() else { throw CancellationError() }
        defer { release() }
        return try await operation()
    }

    private func acquire() async -> Bool {
        guard Task.isCancelled == false else { return false }
        if activeLoads < maximumConcurrentLoads {
            activeLoads += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func release() {
        if waiters.isEmpty {
            activeLoads -= 1
        } else {
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}

actor SharedImageRepository {
    static let shared = SharedImageRepository()

    private var inFlightDataTasks: [String: Task<ImageDataLoadResult, Never>] = [:]
    private var inFlightTasks: [String: Task<UIImage?, Never>] = [:]
    private var inFlightBlurredTasks: [String: Task<UIImage?, Never>] = [:]
    private var inFlightCarPlayTasks: [String: Task<UIImage?, Never>] = [:]
    nonisolated(unsafe) private static let carPlayMemoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 120
        cache.totalCostLimit = 1024 * 1024 * 32
        return cache
    }()
    private static let ciContext = CIContext(options: [.cacheIntermediates: true])

    nonisolated(unsafe) private static let memoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 120
        cache.totalCostLimit = 1024 * 1024 * 96
        return cache
    }()

    nonisolated(unsafe) private static let blurredMemoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 80
        cache.totalCostLimit = 1024 * 1024 * 96
        return cache
    }()

    nonisolated static func cachedImage(
        for url: URL,
        maxPixelSize: CGFloat = ImageLoaderAndCache.defaultMaxPixelSize,
        profileID: String? = nil
    ) -> UIImage? {
        memoryCache.object(
            forKey: imageCacheKey(
                for: url,
                maxPixelSize: maxPixelSize,
                profileID: profileID
            ) as NSString
        )
    }

    nonisolated static func store(
        _ image: UIImage,
        for url: URL,
        maxPixelSize: CGFloat,
        cost: Int = 0,
        profileID: String? = nil
    ) {
        memoryCache.setObject(
            image,
            forKey: imageCacheKey(
                for: url,
                maxPixelSize: maxPixelSize,
                profileID: profileID
            ) as NSString,
            cost: cost
        )
    }

    /// Decoded sizes commonly requested by visible covers, smallest first.
    nonisolated static let reusableSourcePixelSizes: [CGFloat] = [256, 384, 512, ImageLoaderAndCache.defaultMaxPixelSize]

    /// Memory-only lookup for an already decoded bitmap of `url` that is at
    /// least `minimumPixelSize`, so a derived variant can skip a decode.
    nonisolated static func reusableDecodedImage(
        for url: URL,
        atLeast minimumPixelSize: CGFloat,
        profileID: String? = nil
    ) -> UIImage? {
        if let exact = cachedImage(for: url, maxPixelSize: minimumPixelSize, profileID: profileID) {
            return exact
        }
        for size in reusableSourcePixelSizes where size > minimumPixelSize {
            if let image = cachedImage(for: url, maxPixelSize: size, profileID: profileID) {
                return image
            }
        }
        return nil
    }

    nonisolated private static func storedPixelSizes(serving maxPixelSize: CGFloat) -> [CGFloat] {
        [maxPixelSize] + reusableSourcePixelSizes.filter { $0 > maxPixelSize }
    }

    nonisolated static func cachedBlurredImage(for key: String) -> UIImage? {
        blurredMemoryCache.object(forKey: key as NSString)
    }

    nonisolated static func storeBlurredImage(_ image: UIImage, for key: String, cost: Int = 0) {
        blurredMemoryCache.setObject(image, forKey: key as NSString, cost: cost)
    }

    nonisolated static func memoryCost(for image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return max(cgImage.bytesPerRow * cgImage.height, 1)
        }

        let width = max(Int(image.size.width * image.scale), 1)
        let height = max(Int(image.size.height * image.scale), 1)
        return width * height * 4
    }

    /// A `publicFeed` profile carries no credential, so its artwork is ordinary
    /// public artwork: same cache namespace, same URL cache.
    nonisolated static func artworkProfile(_ profile: PodcastAccessProfile?) -> PodcastAccessProfile? {
        profile?.kind == .publicFeed ? nil : profile
    }

    func image(
        for url: URL,
        maxPixelSize: CGFloat = ImageLoaderAndCache.defaultMaxPixelSize,
        saveTo: URL? = nil,
        profile: PodcastAccessProfile? = nil
    ) async -> UIImage? {
        let profile = Self.artworkProfile(profile)
        let profileID = profile?.id
        if let cached = Self.cachedImage(
            for: url,
            maxPixelSize: maxPixelSize,
            profileID: profileID
        ) {
            return cached
        }

        let cacheKey = Self.imageCacheKey(
            for: url,
            maxPixelSize: maxPixelSize,
            profileID: profileID
        )
        if let task = inFlightTasks[cacheKey] {
            return await task.value
        }

        // A visible cover should not inherit the lower priority of a decorative
        // blurred-image request that happened to reach the repository first.
        let task = Task<UIImage?, Never>(priority: .userInitiated) {
            if let image = await Self.loadPersistedImage(
                   for: url,
                   maxPixelSize: maxPixelSize,
                   profileID: profileID
               ) {
                Self.store(
                    image,
                    for: url,
                    maxPixelSize: maxPixelSize,
                    cost: Self.memoryCost(for: image),
                    profileID: profileID
                )
                return image
            }

            guard let (image, data) = await self.downloadedImage(
                for: url,
                maxPixelSize: maxPixelSize,
                profile: profile
            ) else { return nil }

            if let saveTo {
                try? data.write(to: saveTo)
            }

            Self.store(
                image,
                for: url,
                maxPixelSize: maxPixelSize,
                cost: Self.memoryCost(for: image),
                profileID: profileID
            )
            await Self.persist(
                image,
                sourceURL: url,
                variant: .image(maxPixelSize: maxPixelSize),
                profileID: profileID
            )
            return image
        }

        inFlightTasks[cacheKey] = task
        let image = await task.value
        inFlightTasks[cacheKey] = nil
        return image
    }

    private func downloadedImage(
        for url: URL,
        maxPixelSize: CGFloat,
        profile: PodcastAccessProfile?
    ) async -> (image: UIImage, data: Data)? {
        guard case .success(let data) = await imageData(for: url, profile: profile) else { return nil }
        guard let image = await Self.decode(data, maxPixelSize: maxPixelSize) else {
            await ArtworkRecoveryCoordinator.shared.recordFailure(
                Self.recoveryKey(for: url, profileID: profile?.id),
                failure: .invalidContent
            )
            if profile == nil {
                URLCache.shared.removeCachedResponse(for: URLRequest(url: url))
            }
            return nil
        }
        return (image, data)
    }

    /// Makes sure a list row's cover, and its blurred background when
    /// `blurRadius` is set, are on disk. The memory cache is left alone, so
    /// filling a large library never evicts covers that are in use.
    func storeRowArtworkOnDisk(
        for url: URL,
        coverPixelSize: CGFloat,
        blurRadius: CGFloat?,
        blurPixelSize: CGFloat,
        profile: PodcastAccessProfile?
    ) async {
        guard url.isFileURL == false else { return }
        let profile = Self.artworkProfile(profile)
        let profileID = profile?.id
        let cover = ArtworkDiskCache.Variant.image(maxPixelSize: coverPixelSize)

        var hasCover = false
        for size in Self.storedPixelSizes(serving: coverPixelSize) where hasCover == false {
            hasCover = await ArtworkDiskCache.shared.contains(
                url, variant: .image(maxPixelSize: size), profileID: profileID
            )
        }
        var missingBlur: (radius: CGFloat, variant: ArtworkDiskCache.Variant)?
        if let blurRadius {
            let variant = ArtworkDiskCache.Variant.blurred(radius: blurRadius, maxPixelSize: blurPixelSize)
            if await ArtworkDiskCache.shared.contains(url, variant: variant, profileID: profileID) == false {
                missingBlur = (blurRadius, variant)
            }
        }
        guard hasCover == false || missingBlur != nil else { return }

        let image: UIImage?
        if hasCover {
            image = await Self.loadPersistedImage(for: url, maxPixelSize: coverPixelSize, profileID: profileID)
        } else {
            image = await downloadedImage(for: url, maxPixelSize: coverPixelSize, profile: profile)?.image
            if let image {
                await Self.persist(image, sourceURL: url, variant: cover, profileID: profileID)
            }
        }
        guard let image, let missingBlur,
              let blurred = await Self.blur(from: image, radius: missingBlur.radius, maxPixelSize: blurPixelSize) else {
            return
        }
        await Self.persist(
            blurred,
            sourceURL: url,
            variant: missingBlur.variant,
            profileID: profileID,
            isOpaque: Self.hasAlpha(image) == false
        )
    }

    /// Uses a cache namespace that cannot be populated by the general-purpose decoder.
    func carPlayImage(for url: URL, maxPixelSize: Int) async -> UIImage? {
        let budget = min(max(maxPixelSize, 1), 512)
        let key = "\(url.absoluteString)|carplay-bitmap-v1|\(budget)"
        if let cached = Self.carPlayMemoryCache.object(forKey: key as NSString) { return cached }
        if let task = inFlightCarPlayTasks[key] { return await task.value }
        let task = Task<UIImage?, Never>(priority: .userInitiated) {
            guard case .success(let data) = await self.imageData(for: url),
                  let image = ImageLoaderAndCache.makeCarPlayUIImage(from: data, maxPixelSize: budget) else {
                return nil
            }
            return image
        }
        inFlightCarPlayTasks[key] = task
        let image = await task.value
        inFlightCarPlayTasks[key] = nil
        if let image {
            Self.carPlayMemoryCache.setObject(image, forKey: key as NSString,
                                             cost: Self.memoryCost(for: image))
        }
        return image
    }

    /// Memory or disk only; never starts a download.
    func persistedImage(
        for url: URL,
        maxPixelSize: CGFloat = ImageLoaderAndCache.defaultMaxPixelSize,
        profileID: String? = nil
    ) async -> UIImage? {
        if let cached = Self.cachedImage(for: url, maxPixelSize: maxPixelSize, profileID: profileID) {
            return cached
        }
        guard let image = await Self.loadPersistedImage(
            for: url,
            maxPixelSize: maxPixelSize,
            profileID: profileID
        ) else {
            return nil
        }
        Self.store(
            image,
            for: url,
            maxPixelSize: maxPixelSize,
            cost: Self.memoryCost(for: image),
            profileID: profileID
        )
        return image
    }

    func blurredImage(
        for url: URL,
        radius: CGFloat,
        maxPixelSize: CGFloat = ImageLoaderAndCache.defaultMaxPixelSize,
        saveTo: URL? = nil,
        profile: PodcastAccessProfile? = nil
    ) async -> UIImage? {
        let profile = Self.artworkProfile(profile)
        let profileID = profile?.id
        let key = Self.blurredCacheKey(
            for: url,
            radius: radius,
            maxPixelSize: maxPixelSize,
            profileID: profileID
        )
        if let cached = Self.cachedBlurredImage(for: key) {
            return cached
        }

        if let task = inFlightBlurredTasks[key] {
            return await task.value
        }

        let task = Task<UIImage?, Never>(priority: .utility) {
            if let image = await Self.loadPersistedBlurredImage(
                   for: url,
                   radius: radius,
                   maxPixelSize: maxPixelSize,
                   profileID: profileID
               ) {
                Self.storeBlurredImage(image, for: key, cost: Self.memoryCost(for: image))
                return image
            }

            // Reuse a bitmap the foreground cover already decoded (for
            // example the Library row's 384 px cover) instead of decoding the
            // same source a second time at the blur size.
            let reusableSource = Self.reusableDecodedImage(
                for: url,
                atLeast: maxPixelSize,
                profileID: profileID
            )
            let decodedSource: UIImage?
            if let reusableSource {
                decodedSource = reusableSource
            } else {
                decodedSource = await self.image(
                    for: url,
                    maxPixelSize: maxPixelSize,
                    saveTo: saveTo,
                    profile: profile
                )
            }
            guard let sourceImage = decodedSource,
                  let blurredImage = await Self.blur(
                    from: sourceImage,
                    radius: radius,
                    maxPixelSize: maxPixelSize
                  ) else {
                return nil
            }

            Self.storeBlurredImage(blurredImage, for: key, cost: Self.memoryCost(for: blurredImage))
            await Self.persist(
                blurredImage,
                sourceURL: url,
                variant: .blurred(radius: radius, maxPixelSize: maxPixelSize),
                profileID: profileID,
                // Core Image output always has an alpha channel. Only keep it
                // (as a much larger PNG) when the source really had one.
                isOpaque: Self.hasAlpha(sourceImage) == false
            )
            return blurredImage
        }

        inFlightBlurredTasks[key] = task
        let image = await task.value
        inFlightBlurredTasks[key] = nil
        return image
    }

    /// Coalesces the original byte download independently of decoded size.
    /// Inbox rows, blurred backgrounds, and larger destinations can therefore
    /// request the same artwork concurrently without starting multiple HTTP
    /// transfers for that URL.
    private func imageData(for url: URL, profile: PodcastAccessProfile? = nil) async -> ImageDataLoadResult {
        let taskKey = url.absoluteString + "|profile:" + (profile?.id ?? "public")
        if let task = inFlightDataTasks[taskKey] {
            return await task.value
        }

        let task = Task<ImageDataLoadResult, Never>(priority: .userInitiated) {
            await ArtworkRecoveryCoordinator.shared.load(
                key: Self.recoveryKey(for: url, profileID: profile?.id)
            ) {
                await ImageLoaderAndCache.loadImageDataResult(from: url, profile: profile)
            }
        }
        inFlightDataTasks[taskKey] = task
        let data = await task.value
        inFlightDataTasks[taskKey] = nil
        return data
    }

    func persistedBlurredImage(
        for url: URL,
        radius: CGFloat,
        maxPixelSize: CGFloat = ImageLoaderAndCache.defaultMaxPixelSize,
        profileID: String? = nil
    ) async -> UIImage? {
        let key = Self.blurredCacheKey(for: url, radius: radius, maxPixelSize: maxPixelSize, profileID: profileID)
        if let cached = Self.cachedBlurredImage(for: key) {
            return cached
        }
        guard let image = await Self.loadPersistedBlurredImage(
            for: url,
            radius: radius,
            maxPixelSize: maxPixelSize,
            profileID: profileID
        ) else {
            return nil
        }
        Self.storeBlurredImage(image, for: key, cost: Self.memoryCost(for: image))
        return image
    }

    nonisolated static func imageCacheKey(
        for url: URL,
        maxPixelSize: CGFloat,
        profileID: String? = nil
    ) -> String {
        let scope = profileID ?? "public"
        return "\(url.absoluteString)|profile:\(scope)|max:\(Int(maxPixelSize.rounded(.up)))"
    }

    nonisolated static func recoveryKey(for url: URL, profileID: String?) -> String {
        "\(url.absoluteString)|profile:\(profileID ?? "public")"
    }

    nonisolated static func blurredCacheKey(
        for url: URL,
        radius: CGFloat,
        maxPixelSize: CGFloat = ImageLoaderAndCache.defaultMaxPixelSize,
        profileID: String? = nil
    ) -> String {
        let scope = profileID ?? "public"
        return "\(url.absoluteString)|profile:\(scope)|blur:\(Int(radius.rounded()))|max:\(Int(maxPixelSize.rounded()))"
    }

    nonisolated private static func makeBlurredImage(
        from image: UIImage,
        radius: CGFloat,
        maxPixelSize: CGFloat
    ) -> UIImage? {
#if canImport(UIKit)
        guard let inputImage = CIImage(image: image) else { return nil }
#else
        guard let sourceImage = image.cgImage else { return nil }
        let inputImage = CIImage(cgImage: sourceImage)
#endif

        let longestEdge = max(inputImage.extent.width, inputImage.extent.height)
        let scale = longestEdge > 0 ? min(1, max(maxPixelSize, 1) / longestEdge) : 1
        let scaledImage = scale < 1
            ? inputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            : inputImage
        let clampedImage = scaledImage.clampedToExtent()
        let blurredImage = clampedImage
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            .cropped(to: scaledImage.extent)

        guard let cgImage = ciContext.createCGImage(blurredImage, from: scaledImage.extent) else {
            return nil
        }

        return UIImage(cgImage: cgImage, scale: image.scale, orientation: image.imageOrientation)
    }

    // Reading, decoding, blurring and encoding are `@concurrent` so that one
    // slow cover never queues every other cover behind this actor.

    @concurrent
    private static func decode(_ data: Data, maxPixelSize: CGFloat) async -> UIImage? {
        ImageLoaderAndCache.makeUIImage(from: data, maxPixelSize: maxPixelSize)
    }

    @concurrent
    private static func blur(
        from image: UIImage,
        radius: CGFloat,
        maxPixelSize: CGFloat
    ) async -> UIImage? {
        makeBlurredImage(from: image, radius: radius, maxPixelSize: maxPixelSize)
    }

    @concurrent
    private static func loadPersistedImage(
        for url: URL,
        maxPixelSize: CGFloat,
        profileID: String?
    ) async -> UIImage? {
        guard url.isFileURL == false else { return nil }

        // A larger stored variant (for example the 512 px row cover, or the
        // full-size one kept for downloaded episodes) serves smaller requests.
        for size in storedPixelSizes(serving: maxPixelSize) {
            if let data = await ArtworkDiskCache.shared.cachedData(
                for: url,
                variant: .image(maxPixelSize: size),
                profileID: profileID
            ) {
                return ImageLoaderAndCache.makeUIImage(from: data, maxPixelSize: maxPixelSize)
            }
        }
        return nil
    }

    @concurrent
    private static func loadPersistedBlurredImage(
        for url: URL,
        radius: CGFloat,
        maxPixelSize: CGFloat,
        profileID: String?
    ) async -> UIImage? {
        guard url.isFileURL == false,
              let data = await ArtworkDiskCache.shared.cachedData(
                for: url,
                variant: .blurred(radius: radius, maxPixelSize: maxPixelSize),
                profileID: profileID
              ) else {
            return nil
        }
        return ImageLoaderAndCache.makeUIImage(from: data, maxPixelSize: maxPixelSize)
    }

    @concurrent
    private static func persist(
        _ image: UIImage,
        sourceURL: URL,
        variant: ArtworkDiskCache.Variant,
        profileID: String?,
        isOpaque: Bool = false
    ) async {
        guard sourceURL.isFileURL == false,
              let data = encodedCacheData(for: image, isOpaque: isOpaque) else {
            return
        }
        await ArtworkDiskCache.shared.store(data, for: sourceURL, variant: variant, profileID: profileID)
    }

    nonisolated private static func hasAlpha(_ image: UIImage) -> Bool {
        switch image.cgImage?.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast:
            true
        default:
            false
        }
    }

    nonisolated static func encodedCacheData(for image: UIImage, isOpaque: Bool = false) -> Data? {
        isOpaque == false && hasAlpha(image)
            ? image.pngData()
            : image.jpegData(compressionQuality: 0.82)
    }
}

struct ImageWithURL: View {
    @StateObject private var loader: ImageLoaderAndCache

    init(_ url: URL, saveTo: URL? = nil) {
        _loader = StateObject(wrappedValue: ImageLoaderAndCache(imageURL: url, saveTo: saveTo))
    }
    
    func uiImage() -> UIImage{
        loader.image ?? UIImage()
    }

    var body: some View {
        Group {
            if let image = loader.image {
                Image(uiImage: image)
                    .resizable()
                    .clipped()
            } else {
                ProgressView()
            }
        }
    }
}

@MainActor
class ImageLoaderAndCache: ObservableObject {
    nonisolated static let defaultMaxPixelSize: CGFloat = 1400

    @Published var image: UIImage?

    init(imageURL: URL, saveTo: URL? = nil, profile: PodcastAccessProfile? = nil) {
        Task {
            self.image = await Self.loadUIImage(from: imageURL, saveTo: saveTo, profile: profile)
        }
    }

    nonisolated static func loadImageData(
        from url: URL,
        saveTo: URL?,
        profile: PodcastAccessProfile? = nil
    ) async -> Data? {
        guard case .success(let data) = await loadImageDataResult(from: url, profile: profile) else {
            return nil
        }
        if let saveTo { try? data.write(to: saveTo) }
        return data
    }

    nonisolated static func loadImageDataResult(
        from url: URL,
        profile: PodcastAccessProfile? = nil
    ) async -> ImageDataLoadResult {
        guard url.isFileURL || url.scheme?.lowercased() != "about" else {
            return .failure(.permanentHTTP)
        }

        if url.isFileURL {
            guard let data = try? Data(contentsOf: url), isImageData(data) else {
                return .failure(.permanentHTTP)
            }
            return .success(data)
        }

        guard let wireURL = try? PodcastNetworkPrivacyPolicy.wireURL(for: url, purpose: .artwork) else {
            return .failure(.permanentHTTP)
        }
        let request = URLRequest(url: wireURL, cachePolicy: .returnCacheDataElseLoad)
        let cache = URLCache.shared
        cache.memoryCapacity = 1024 * 1024 * 16
        cache.diskCapacity = 1024 * 1024 * 200

        // A public URL cache key does not include Authorization headers. Do
        // not let a protected request reuse or populate that shared cache.
        if profile == nil,
           let cached = cache.cachedResponse(for: request)?.data {
            if isImageData(cached) { return .success(cached) }
            cache.removeCachedResponse(for: request)
        }

        do {
            let data: Data
            let response: URLResponse
            (data, response) = try await ArtworkLoadConcurrencyLimiter.shared.withPermit {
                try await PodcastHTTPClient.shared.data(for: request, profile: profile, purpose: .artwork)
            }
            guard data.count <= 20 * 1024 * 1024, isImageData(data) else {
                cache.removeCachedResponse(for: request)
                return .failure(.invalidContent)
            }
            if profile == nil {
                let cachedResponse = CachedURLResponse(response: response, data: data)
                cache.storeCachedResponse(cachedResponse, for: request)
            }
            return .success(data)
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch let error as PodcastHTTPError {
            switch error {
            case .invalidResponse:
                return .failure(.transport)
            case .httpStatus(let code, _, _, let retryAfter):
                if code == 401 || code == 403 { return .failure(.authentication) }
                if code == 429 || code == 503 {
                    let delay = retryAfter.map { max(0, $0.timeIntervalSinceNow) }
                    return .failure(.server(statusCode: code, retryAfter: delay))
                }
                if (500..<600).contains(code) { return .failure(.server(statusCode: code, retryAfter: nil)) }
                return .failure(.permanentHTTP)
            }
        } catch let error as URLError {
            if error.code == .cancelled { return .failure(.cancelled) }
            if [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code) {
                return .failure(.offline)
            }
            return .failure(.transport)
        } catch {
            return .failure(.transport)
        }
    }

    nonisolated private static func isImageData(_ data: Data) -> Bool {
        guard data.isEmpty == false,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return false }
        return width > 0 && height > 0 && width <= 20_000 && height <= 20_000
    }

    nonisolated static func makeUIImage(from data: Data, maxPixelSize: CGFloat = defaultMaxPixelSize) -> UIImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]

        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return UIImage(data: data)
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(Int(maxPixelSize.rounded(.up)), 1),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: true
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            return UIImage(data: data)
        }

        return UIImage(cgImage: cgImage)
    }

    /// Strict decoder for optional CarPlay artwork. It deliberately has no UIImage(data:) fallback.
    nonisolated static func makeCarPlayUIImage(from data: Data, maxPixelSize: Int) -> UIImage? {
        let budget = min(max(maxPixelSize, 1), 512)
        guard data.isEmpty == false, data.count <= 20 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 20_000, height <= 20_000,
              width <= 100_000_000 / height,
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: budget,
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary),
              cgImage.width > 0, cgImage.height > 0,
              cgImage.width <= budget, cgImage.height <= budget else { return nil }
        return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
    }
    
    nonisolated static func loadUIImage(
        from url: URL,
        maxPixelSize: CGFloat = defaultMaxPixelSize,
        saveTo: URL? = nil,
        profile: PodcastAccessProfile? = nil
    ) async -> UIImage? {
        await SharedImageRepository.shared.image(
            for: url,
            maxPixelSize: maxPixelSize,
            saveTo: saveTo,
            profile: profile
        )
    }

    nonisolated static func loadPersistedUIImage(
        from url: URL,
        maxPixelSize: CGFloat = defaultMaxPixelSize,
        profileID: String? = nil
    ) async -> UIImage? {
        await SharedImageRepository.shared.persistedImage(
            for: url,
            maxPixelSize: maxPixelSize,
            profileID: profileID
        )
    }

    nonisolated static func loadBlurredUIImage(
        from url: URL,
        radius: CGFloat,
        maxPixelSize: CGFloat = defaultMaxPixelSize,
        saveTo: URL? = nil,
        profile: PodcastAccessProfile? = nil
    ) async -> UIImage? {
        await SharedImageRepository.shared.blurredImage(
            for: url,
            radius: radius,
            maxPixelSize: maxPixelSize,
            saveTo: saveTo,
            profile: profile
        )
    }

    nonisolated static func loadPersistedBlurredUIImage(
        from url: URL,
        radius: CGFloat,
        maxPixelSize: CGFloat = defaultMaxPixelSize,
        profileID: String? = nil
    ) async -> UIImage? {
        await SharedImageRepository.shared.persistedBlurredImage(
            for: url,
            radius: radius,
            maxPixelSize: maxPixelSize,
            profileID: profileID
        )
    }
}

struct ProtectedAsyncImage<Content: View>: View {
    let url: URL?
    @ViewBuilder let content: (Image?) -> Content
    @State private var loadedImage: UIImage?

    var body: some View {
        content(loadedImage.map(Image.init(uiImage:)))
            .task(id: url) {
                guard let url else {
                    loadedImage = nil
                    return
                }
                let data = await ImageLoaderAndCache.loadImageData(from: url, saveTo: nil)
                loadedImage = data.flatMap { ImageLoaderAndCache.makeUIImage(from: $0) }
            }
    }
}


struct ImageWithData: View {
    
     var image:Image?
    var data : Data
    
    
    init(_ data: Data) {
        
        self.data = data
        self.image = createImage()
      //  // print("load image from data")
    }
    
    var body: some View {
        image?
            .resizable()
            
    }
    
    func uiImage() -> UIImage{
        ImageLoaderAndCache.makeUIImage(from: data) ?? UIImage()
    }
    
    func createImage() -> Image {
        let cover: UIImage = uiImage()
        return Image(uiImage: cover)
    }
}
