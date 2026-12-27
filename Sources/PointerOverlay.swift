import CoreImage
import CoreVideo
import Foundation

/// The native pointer panel is outside a single-window capture. Composite its hotspot
/// into the shared pixels without modifying the system's ScreenCaptureKit buffers.
final class PointerOverlay {
    private let lock = NSLock()
    private weak var driver: InputDriver?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var size = CGSize.zero
    private static let normal = marker(pressed: false)
    private static let pressed = marker(pressed: true)

    func bind(_ input: InputDriver?) {
        lock.withLock { driver = input }
    }

    var sample: OSDPointer? {
        lock.withLock { driver?.pointer }
    }

    static func pixel(_ sample: OSDPointer, width: Int, height: Int) -> CGPoint? {
        guard sample.visible, (0..<1).contains(sample.x), (0..<1).contains(sample.y),
              width > 0, height > 0 else { return nil }
        return CGPoint(x: min(width - 1, Int(sample.x * Double(width))),
                       y: min(height - 1, Int(sample.y * Double(height))))
    }

    private static func marker(pressed: Bool) -> CIImage? {
        guard let canvas = CGContext(data:nil, width:48, height:48, bitsPerComponent:8, bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(), bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        canvas.translateBy(x:14, y:34)
        canvas.scaleBy(x:1, y:-1)
        let blue = CGColor(srgbRed:0.08, green:0.34, blue:1, alpha:1)
        let white = CGColor(gray:1,alpha:1)
        if pressed {
            let circle = CGRect(x:-11,y:-11,width:22,height:22)
            canvas.setStrokeColor(white)
            canvas.setLineWidth(4)
            canvas.strokeEllipse(in:circle)
            canvas.setStrokeColor(blue)
            canvas.setLineWidth(2)
            canvas.strokeEllipse(in:circle)
        }
        myb_draw_pointer(canvas)
        return canvas.makeImage().map { CIImage(cgImage:$0) }
    }

    private func composite(_ sample: OSDPointer, over frame: CIImage) -> (CIImage, CGPoint)? {
        let rect = frame.extent
        guard let point = Self.pixel(sample,width:Int(rect.width),height:Int(rect.height)),
              let marker = sample.down ? Self.pressed : Self.normal else { return nil }
        // Core Image has a bottom-left origin. Input coordinates and model images use top-left.
        let offset = CGAffineTransform(translationX:point.x - 14, y:rect.height - point.y - 34)
        return (marker.transformed(by:offset).composited(over:frame).cropped(to:rect), point)
    }

    /// Called only on the serial SCStream output queue. Back pressure drops a composite,
    /// never the incoming frame, and the stream retains its negotiated NV12 format.
    func video(_ pixels: CVPixelBuffer, cursor: OSDPointer?) -> CVPixelBuffer {
        guard let cursor, let (image, _) = composite(cursor,over:CIImage(cvPixelBuffer:pixels)) else { return pixels }
        let width = CVPixelBufferGetWidth(pixels)
        let height = CVPixelBufferGetHeight(pixels)
        if pool == nil || size != image.extent.size {
            let attributes: [CFString:Any] = [
                kCVPixelBufferWidthKey:width, kCVPixelBufferHeightKey:height,
                kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey:[:], kCVPixelBufferMetalCompatibilityKey:true
            ]
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess else { return pixels }
            size = image.extent.size
        }
        var output: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: 4] as CFDictionary
        guard let pool, CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,pool,limit,&output) == kCVReturnSuccess,
              let output else { return pixels }
        context.render(image, to:output, bounds:image.extent, colorSpace:CGColorSpaceCreateDeviceRGB())
        return output
    }

    func jpeg(_ pixels: CVPixelBuffer, cursor: OSDPointer?) -> (Data, CGPoint?)? {
        let source = CIImage(cvPixelBuffer:pixels)
        let marked = cursor.flatMap { composite($0,over:source) }
        let quality = CIImageRepresentationOption(rawValue:kCGImageDestinationLossyCompressionQuality as String)
        guard let data = context.jpegRepresentation(of:marked?.0 ?? source, colorSpace:CGColorSpaceCreateDeviceRGB(),
                                                   options:[quality:0.84]), data.count < 4 * 1024 * 1024 else { return nil }
        return (data,marked?.1)
    }
}
