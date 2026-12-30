import Metal
import QuartzCore
import UIKit

typealias RGBA = SIMD4<Float>

extension RGBA {
    init(hex: String, _ alpha: Float = 1) {
        let v = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x888888
        self.init(Float(v >> 16 & 255) / 255, Float(v >> 8 & 255) / 255, Float(v & 255) / 255, alpha)
    }
    func alpha(_ a: Float) -> RGBA { RGBA(x, y, z, a) }
    /// White or ink, whichever reads better on this color.
    var on: RGBA { 0.299 * x + 0.587 * y + 0.114 * z > 0.62 ? Ink.ink : RGBA(1, 1, 1, 1) }
}

/// The colors of the web client.
enum Ink {
    static let paper = RGBA(hex: "fbfcfd"), panel = RGBA(hex: "ffffff"), ink = RGBA(hex: "15202b"), soft = RGBA(hex: "4a5866")
    static let faint = RGBA(hex: "66737f"), rule = RGBA(hex: "dde3e8"), grid = RGBA(hex: "14202b", 0.07), accent = RGBA(hex: "0b6466")
    static let hole = RGBA(hex: "b8c2cb"), average = RGBA(hex: "b48214", 0.14), outside = RGBA(hex: "eef1f4")
    static let channels = ["c2410c", "2457c5", "15803d", "a21caf", "b45309", "0e7490"].map { RGBA(hex: $0) }
}

/// One shape. Everything on the canvas is one of these, drawn in order in a single call.
struct Shape {
    var rect: SIMD4<Float>          // x, y, width, height in points; for a line x0, y0, x1, y1
    var color: RGBA
    var uv: SIMD4<Float> = .zero
    var more: SIMD4<Float>          // kind, radius or half width, stroke width, phase of the hatching
}

/// The shapes of one frame.
struct Shapes {
    var shapes = ContiguousArray<Shape>()

    mutating func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ c: RGBA) {
        shapes.append(Shape(rect: [Float(x), Float(y), Float(w), Float(h)], color: c, more: [0, 0, 0, 0]))
    }
    mutating func round(_ r: CGRect, _ radius: Double, _ c: RGBA, stroke: Double = 0) {
        shapes.append(Shape(rect: [Float(r.minX), Float(r.minY), Float(r.width), Float(r.height)], color: c,
                            more: [1, Float(min(radius, r.width / 2, r.height / 2)), Float(stroke), 0]))
    }
    /// Slanted lines, the usual sign for "nothing here". They move along with the signal.
    mutating func hatch(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ c: RGBA, phase: Double) {
        shapes.append(Shape(rect: [Float(x), Float(y), Float(w), Float(h)], color: c, more: [2, 0, 0, Float(phase)]))
    }
    mutating func line(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double, _ width: Double, _ c: RGBA) {
        shapes.append(Shape(rect: [Float(x0), Float(y0), Float(x1), Float(y1)], color: c, more: [4, Float(width / 2), 0, 0]))
    }
    /// A word, at its left edge and vertical middle. Cut off at `room`.
    mutating func text(_ g: Glyphs.Word, _ x: Double, _ midY: Double, _ c: RGBA, room: Double = .infinity) {
        let w = min(g.size.width, room)
        guard w > 0 else { return }
        var uv = g.uv
        uv.z *= Float(w / g.size.width)
        shapes.append(Shape(rect: [Float(x), Float(midY - g.size.height / 2), Float(w), Float(g.size.height)], color: c, uv: uv, more: [3, 0, 0, 0]))
    }
}

/// Words, drawn once with Core Text and kept in one texture.
@MainActor
final class Glyphs {
    struct Word { var uv: SIMD4<Float>; var size: CGSize }
    let texture: MTLTexture
    private let scale: Double
    private let side = 2048
    private var words: [String: Word] = [:]
    private var x = 0, y = 0, row = 0
    /// Set when the texture was full and started over: what is on screen has to be drawn again.
    private(set) var restarted = false

    init(_ device: MTLDevice, scale: Double) {
        self.scale = scale
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: side, height: side, mipmapped: false)
        d.usage = .shaderRead
        texture = device.makeTexture(descriptor: d)!
    }

    func clear() { words = [:]; x = 0; y = 0; row = 0; restarted = true }
    func settled() -> Bool { defer { restarted = false }; return !restarted }

    func word(_ s: String, _ font: UIFont) -> Word {
        let key = "\(font.fontName)\(font.pointSize)\u{1}\(s)"
        if let w = words[key] { return w }
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: UIColor.white])
        let b = a.size()
        return add(key, CGSize(width: ceil(b.width) + 1, height: ceil(b.height))) { a.draw(at: .zero) }
    }

    func symbol(_ name: String, _ size: Double) -> Word {
        let key = "\u{2}\(size)\(name)"
        if let w = words[key] { return w }
        let i = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .semibold))!
            .withTintColor(.white, renderingMode: .alwaysOriginal)
        return add(key, i.size) { i.draw(at: .zero) }
    }

    private func add(_ key: String, _ size: CGSize, _ draw: () -> Void) -> Word {
        let w = min(side, Int(ceil(size.width * scale))), h = min(side, Int(ceil(size.height * scale)))
        if x + w > side { x = 0; y += row + 1; row = 0 }
        if y + h > side { clear() }
        var px = [UInt8](repeating: 0, count: w * h)
        px.withUnsafeMutableBytes { p in
            let g = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            g.translateBy(x: 0, y: Double(h)); g.scaleBy(x: scale, y: -scale)
            UIGraphicsPushContext(g); draw(); UIGraphicsPopContext()
        }
        texture.replace(region: MTLRegionMake2D(x, y, w, h), mipmapLevel: 0, withBytes: px, bytesPerRow: w)
        let s = Float(side)
        let word = Word(uv: [Float(x) / s, Float(y) / s, Float(w) / s, Float(h) / s], size: CGSize(width: Double(w) / scale, height: Double(h) / scale))
        words[key] = word
        x += w + 1; row = max(row, h)
        return word
    }
}

@MainActor
final class Renderer {
    let device: MTLDevice
    let glyphs: Glyphs
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var buffers: [MTLBuffer?] = [nil, nil, nil]
    private var turn = 0
    private let free = DispatchSemaphore(value: 3)

    init?(scale: Double) {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue(),
              let lib = try? d.makeLibrary(source: Self.shaders, options: nil) else { return nil }
        device = d; queue = q
        glyphs = Glyphs(d, scale: scale)
        let p = MTLRenderPipelineDescriptor()
        p.vertexFunction = lib.makeFunction(name: "corner")
        p.fragmentFunction = lib.makeFunction(name: "ink")
        let c = p.colorAttachments[0]!
        c.pixelFormat = .bgra8Unorm
        c.isBlendingEnabled = true
        c.sourceRGBBlendFactor = .sourceAlpha; c.destinationRGBBlendFactor = .oneMinusSourceAlpha
        c.sourceAlphaBlendFactor = .one; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        guard let s = try? d.makeRenderPipelineState(descriptor: p) else { return nil }
        pipeline = s
    }

    func draw(_ scene: Shapes, in layer: CAMetalLayer, size: CGSize) {
        guard !scene.shapes.isEmpty, let drawable = layer.nextDrawable(), let cmd = queue.makeCommandBuffer() else { return }
        free.wait()
        turn = (turn + 1) % 3
        let need = scene.shapes.count * MemoryLayout<Shape>.stride
        if (buffers[turn]?.length ?? 0) < need { buffers[turn] = device.makeBuffer(length: need * 3 / 2, options: .storageModeShared) }
        let buffer = buffers[turn]!
        scene.shapes.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: need) }
        let pass = MTLRenderPassDescriptor()
        let a = pass.colorAttachments[0]!, p = Ink.paper
        a.texture = drawable.texture
        a.loadAction = .clear; a.storeAction = .store
        a.clearColor = MTLClearColor(red: Double(p.x), green: Double(p.y), blue: Double(p.z), alpha: 1)
        let e = cmd.makeRenderCommandEncoder(descriptor: pass)!
        var view = SIMD4<Float>(Float(size.width), Float(size.height), Float(layer.contentsScale), 0)
        e.setRenderPipelineState(pipeline)
        e.setVertexBuffer(buffer, offset: 0, index: 0)
        e.setVertexBytes(&view, length: 16, index: 1)
        e.setFragmentBytes(&view, length: 16, index: 1)
        e.setFragmentTexture(glyphs.texture, index: 0)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: scene.shapes.count)
        e.endEncoding()
        let free = free
        cmd.addCompletedHandler { _ in free.signal() }
        cmd.present(drawable)
        cmd.commit()
    }

    /// Compiled on the phone when the app starts, so building the app does not need the Metal toolchain.
    private static let shaders = """
    #include <metal_stdlib>
    using namespace metal;
    struct Shape { float4 rect, color, uv, more; };
    struct Out { float4 at [[position]]; float2 p, size, uv; float4 color [[flat]]; float4 more [[flat]]; };

    vertex Out corner(uint v [[vertex_id]], uint i [[instance_id]], const device Shape *shapes [[buffer(0)]], constant float4 &view [[buffer(1)]]) {
        Shape s = shapes[i];
        float2 k = float2(v & 1, v >> 1), pos;
        Out o;
        o.color = s.color; o.more = s.more; o.uv = s.uv.xy + k * s.uv.zw;
        if (s.more.x == 4) {                    // a line: a box around it, one pixel wider than it is
            float2 a = s.rect.xy, b = s.rect.zw, d = b - a;
            float len = max(length(d), 1e-4), r = s.more.y + 1 / view.z;
            float2 u = d / len, n = float2(-u.y, u.x);
            o.size = float2(len, 0);
            o.p = float2(k.x * (len + 2 * r) - r, (k.y * 2 - 1) * r);
            pos = a + u * o.p.x + n * o.p.y;
        } else {
            float grow = s.more.x == 1 ? 1 / view.z : 0;
            o.size = s.rect.zw;
            o.p = k * (o.size + 2 * grow) - grow;
            pos = s.rect.xy + o.p;
        }
        o.at = float4(pos.x / view.x * 2 - 1, 1 - pos.y / view.y * 2, 0, 1);
        return o;
    }

    fragment float4 ink(Out o [[stage_in]], constant float4 &view [[buffer(1)]], texture2d<float> words [[texture(0)]]) {
        float4 c = o.color;
        float px = 1 / view.z;
        if (o.more.x == 1) {
            float r = o.more.y;
            float2 h = o.size / 2, q = abs(o.p - h) - h + r;
            float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
            float a = saturate(0.5 - d / px);
            if (o.more.z > 0) a *= saturate(0.5 + (d + o.more.z) / px);
            c.a *= a;
        } else if (o.more.x == 2) {
            float t = fract((o.p.x + o.more.w + o.p.y) / 8.0) * 8.0;
            float d = abs(t - 4.0) * 0.7071 - 0.6;
            c.a *= saturate(0.5 - d / px);
        } else if (o.more.x == 3) {
            constexpr sampler s(filter::linear);
            c.a *= words.sample(s, o.uv).r;
        } else if (o.more.x == 4) {
            float along = max(max(-o.p.x, o.p.x - o.size.x), 0.0);
            c.a *= saturate(0.5 - (length(float2(along, o.p.y)) - o.more.y) / px);
        }
        return c;
    }
    """
}
