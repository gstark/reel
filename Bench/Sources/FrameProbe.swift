import AppKit
import OpenGL.GL3

func now() -> Double { ProcessInfo.processInfo.systemUptime }

struct Draw: Codable {
    let wall: Double
    let id: Int?
    let costMS: Double
}

final class FrameProbe {
    static let shared = FrameProbe()
    var portrait = false
    private let lock = NSLock()
    private var log = [Draw]()
    var draws: [Draw] { lock.withLock { log } }
    var picture: Int? { lock.withLock { log.last?.id } }

    func reset() { lock.withLock { log.removeAll() } }

    static func install() {
        let original = #selector(VideoLayer.draw(inCGLContext:pixelFormat:forLayerTime:displayTime:))
        method_exchangeImplementations(class_getInstanceMethod(VideoLayer.self, original)!,
                                       class_getInstanceMethod(VideoLayer.self, #selector(VideoLayer.observeDraw))!)
    }

    func record(_ viewport: [GLint], framebuffer: GLint) {
        let start = now()
        let viewWidth = Int(viewport[2]), viewHeight = Int(viewport[3])
        let side = portrait ? min(Double(viewHeight) / 32, Double(viewWidth) / 18)
            : min(Double(viewWidth) / 32, Double(viewHeight) / 18)
        guard side >= 1 else { return }
        let width = Int(ceil(side * (portrait ? 4 : 8))), height = Int(ceil(side * (portrait ? 8 : 4)))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var previous: GLint = 0
        glGetIntegerv(GLenum(GL_READ_FRAMEBUFFER_BINDING), &previous)
        glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), GLuint(framebuffer))
        glReadPixels(viewport[0] + GLint((viewWidth - width) / 2), viewport[1] + GLint((viewHeight - height) / 2),
                     GLsizei(width), GLsizei(height), GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), &bytes)
        glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), GLuint(previous))
        let id = PictureID.sample(portrait: portrait) { horizontal, vertical in
            let row = height / 2 - Int(vertical * side), column = width / 2 + Int(horizontal * side)
            return Int(bytes[4 * (row * width + column)])
        }
        let end = now()
        lock.withLock { log.append(Draw(wall: end, id: id, costMS: (end - start) * 1000)) }
    }
}

extension VideoLayer {
    @objc dynamic fileprivate func observeDraw(_ context: CGLContextObj, format: CGLPixelFormatObj,
                                               time: CFTimeInterval, display: UnsafePointer<CVTimeStamp>?) {
        var viewport = [GLint](repeating: 0, count: 4), framebuffer: GLint = 0
        glGetIntegerv(GLenum(GL_VIEWPORT), &viewport)
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &framebuffer)
        // The exchange sends this call to Reel's original draw method.
        observeDraw(context, format: format, time: time, display: display)
        FrameProbe.shared.record(viewport, framebuffer: framebuffer)
    }
}
