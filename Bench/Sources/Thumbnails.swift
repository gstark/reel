import AppKit
import CoreImage

final class Thumbnails {
    static let shared = Thumbnails()
    private let lock = NSLock()
    private var count = 0
    var total: Int { lock.withLock { count } }

    // Indexed reads create one CGImage per thumbnail on a worker thread, including cache replacements.
    static func install() {
        let selector = NSSelectorFromString("createCGImage:fromRect:")
        let method = class_getInstanceMethod(CIContext.self, selector)!
        typealias Create = @convention(c) (CIContext, Selector, CIImage, CGRect) -> Unmanaged<CGImage>?
        let create = unsafeBitCast(method_getImplementation(method), to: Create.self)
        let observe: @convention(block) (CIContext, CIImage, CGRect) -> Unmanaged<CGImage>? = { context, image, rect in
            let result = create(context, selector, image, rect)
            if result != nil && !Thread.isMainThread && max(rect.width, rect.height) <= 240 {
                shared.lock.withLock { shared.count += 1 }
            }
            return result
        }
        method_setImplementation(method, imp_implementationWithBlock(observe))
    }
}

@MainActor
final class StripCounter {
    let driver: Driver
    let start = Thumbnails.shared.total
    private var first: CGImage?
    private var decoded = 0

    init(_ driver: Driver) {
        self.driver = driver
        if driver.clip.estimated { first = batch.first?.image }
    }

    private var batch: [Thumbnail] {
        guard let frames = Mirror(reflecting: driver.navigator).descendant("decoded") as? [Thumbnail]
        else { fatalError("Missing decoded strip batch") }
        return frames
    }

    // The unindexed reader publishes the entire batch at once.
    func sample() {
        guard driver.clip.estimated else { return }
        let images = batch
        if let image = images.first?.image, image !== first {
            first = image
            decoded += images.count
        }
    }

    var count: Int { driver.clip.estimated ? decoded : Thumbnails.shared.total - start }
}
