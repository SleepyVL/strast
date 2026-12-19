import CoreVideo
import Foundation

//Draws moving test frames so the pipeline can run without ScreenCaptureKit (needs a permission only a person can grant)
//Same 420v format as capture, one brightness byte per pixel and one colour pair per 2x2 block
//Eyes don't notice colour detail as much so this halves the data. v is video range, black is 16 and white 235
public final class TestPatternSource
{
    public let width: Int
    public let height: Int
    private var pool: CVPixelBufferPool?
    private var backgroundLuma: [UInt8]
    private var chromaRow: [UInt8]
    private var noiseState: UInt64 = 0x9E37_79B9_7F4A_7C15

    public init(width: Int, height: Int)
    {
        let evenWidth = max(16, width & ~1) //4:2:0 needs even sizes because colour comes in 2x2 blocks
        self.width = evenWidth
        self.height = max(16, height & ~1)

        //Grey ramp from left to right, worked out once and copied into every row
        backgroundLuma = (0 ..< evenWidth).map { UInt8(16 + ($0 * 200) / (evenWidth - 1)) }

        //Eight colour bars as (Cb, Cr) pairs
        let bars: [(UInt8, UInt8)] = [(128, 128), (16, 146), (166, 16), (54, 34), (202, 222), (90, 240), (240, 110), (128, 128)]
        var row: [UInt8] = []
        row.reserveCapacity(evenWidth)
        for x in 0 ..< evenWidth / 2
        {
            let bar = bars[min(bars.count - 1, (x * 2 * bars.count) / evenWidth)]
            row.append(bar.0)
            row.append(bar.1)
        }
        chromaRow = row

        //A pool reuses pixel buffers instead of making a new 3 MB one every frame
        //IOSurface lets the hardware encoder read them directly
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: self.width,
            kCVPixelBufferHeightKey as String: self.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
    }

    //A bright bar moves right and another moves down so every frame is different
    public func makeFrame(index: Int) -> CVPixelBuffer?
    {
        guard let pool else
        {
            return nil
        }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess, let buffer else
        {
            return nil
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer
        {
            CVPixelBufferUnlockBaseAddress(buffer, [])
        }

        let barWidth = max(8, width / 30)
        let barX = (index * 12) % max(1, width - barWidth)
        let barY = (index * 6) % max(1, height - barWidth)

        //Luma plane
        if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)
        {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) //Rows can be padded, so step by bytesPerRow not width
            let plane = base.assumingMemoryBound(to: UInt8.self)
            backgroundLuma.withUnsafeBufferPointer
            { background in
                for y in 0 ..< height
                {
                    let row = plane + y * stride
                    if y >= barY && y < barY + barWidth
                    {
                        memset(row, 235, width)
                    }
                    else
                    {
                        memcpy(row, background.baseAddress!, width)
                        memset(row + barX, 235, barWidth)
                    }
                }
            }
        }

        //Square of random noise in the bottom right. Noise can't be compressed so it pushes the encoder
        //to full bitrate like a busy screen, which the bandwidth and backpressure tests need
        if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)
        {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let plane = base.assumingMemoryBound(to: UInt8.self)
            let side = min(height / 4, width / 4) & ~7
            for y in (height - side) ..< height
            {
                let row = plane + y * stride + (width - side)
                var x = 0
                while x < side
                {
                    //xorshift, a quick simple random number trick
                    noiseState ^= noiseState << 13
                    noiseState ^= noiseState >> 7
                    noiseState ^= noiseState << 17
                    var bits = noiseState
                    for offset in 0 ..< 8
                    {
                        row[x + offset] = UInt8(16 + (bits & 0xFF) % 220)
                        bits >>= 8
                    }
                    x += 8
                }
            }
        }

        //Chroma plane, half the height
        if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)
        {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let plane = base.assumingMemoryBound(to: UInt8.self)
            chromaRow.withUnsafeBufferPointer
            { colours in
                for y in 0 ..< height / 2
                {
                    memcpy(plane + y * stride, colours.baseAddress!, width)
                }
            }
        }
        return buffer
    }
}

//Helpers for checking pixel buffers in tests
public enum PixelBufferInspector
{
    //Average brightness of a rectangle of the luma plane
    public static func averageLuma(of buffer: CVPixelBuffer, x: Int, y: Int, width: Int, height: Int) -> Double
    {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer
        {
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else
        {
            return 0
        }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let plane = base.assumingMemoryBound(to: UInt8.self)
        var total = 0
        for row in y ..< y + height
        {
            for column in x ..< x + width
            {
                total += Int(plane[row * stride + column])
            }
        }
        return Double(total) / Double(max(1, width * height))
    }
}
