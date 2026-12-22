import CoreGraphics

enum PictureID {
    static func decode(_ cells: [Int]) -> Int? {
        guard cells.count == 32 else { return nil }
        var word = 0
        for index in 0..<16 {
            let left = cells[2 * index], right = cells[2 * index + 1]
            guard min(left, right) < 85, max(left, right) > 170 else { return nil }
            if left < right { word |= 1 << index }
        }
        return word >> 12 == 13 ? word & 4095 : nil
    }

    // The MOV transform turns the coded grid counterclockwise.
    static func sample(portrait: Bool, pixel: (Double, Double) -> Int) -> Int? {
        decode((0..<32).map {
            let horizontal = Double($0 % 8) - 3.5, vertical = Double($0 / 8) - 1.5
            return portrait ? pixel(vertical, -horizontal) : pixel(horizontal, vertical)
        })
    }

    static func read(_ image: CGImage) -> Int? {
        let portrait = image.height > image.width
        let width = image.width, height = image.height
        let side = Double(max(width, height)) / 32
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
        return sample(portrait: portrait) { horizontal, vertical in
            Int(pixels[Int(Double(height) / 2 + vertical * side) * width + Int(Double(width) / 2 + horizontal * side)])
        }
    }
}
