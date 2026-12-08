import AppKit
import CoreGraphics
import CoreImage

// CrackCrew App Icon — Modern Apple Indie Mascot Style (Original Peeking Pose Preserved + Refined Eyes Only):
// - Sleek Apple dark graphite frosted squircle (#222328) for maximum golden-yellow contrast
// - Bold oversized chubby 3D golden-yellow Cracker biscuit peeking playfully from bottom-right (exact original pose!)
// - Signature pastel rainbow chromatic dispersion glass halo rim hugging the scalloped biscuit edge
// - Frosted translucent jelly-glass dome volume + authentic subtle baked cracker dimples
// - Crisp luminous 4-point AI sparkles floating in the upper-left negative space
// - Refined forward-facing eyes: left rounded vertical pill + right crisp playful "<" wink!

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
let size: CGFloat = 1024
let cs = CGColorSpaceCreateDeviceRGB()
let ciContext = CIContext(options: [.useSoftwareRenderer: false])

func makeBitmapContext() -> (NSBitmapImageRep, CGContext) {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(size),
        pixelsHigh: Int(size),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high
    return (rep, ctx)
}

func gaussianBlur(rep: NSBitmapImageRep, radius: CGFloat) -> CGImage? {
    guard let cgImg = rep.cgImage else { return nil }
    let ciImg = CIImage(cgImage: cgImg)
    guard let filter = CIFilter(name: "CIGaussianBlur") else { return cgImg }
    filter.setValue(ciImg, forKey: kCIInputImageKey)
    filter.setValue(radius, forKey: kCIInputRadiusKey)
    guard let output = filter.outputImage else { return cgImg }
    return ciContext.createCGImage(output, from: CGRect(x: 0, y: 0, width: size, height: size))
}

func drawSoftBloom(_ ctx: CGContext, x: CGFloat, y: CGFloat, r: CGFloat, rgb: (CGFloat, CGFloat, CGFloat), alpha: CGFloat) {
    let cols = [
        CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: alpha),
        CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: alpha * 0.35),
        CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 0.0)
    ] as CFArray
    if let g = CGGradient(colorsSpace: cs, colors: cols, locations: [0.0, 0.52, 1.0]) {
        ctx.drawRadialGradient(g, startCenter: CGPoint(x: x, y: y), startRadius: 2, endCenter: CGPoint(x: x, y: y), endRadius: r, options: [])
    }
}

/// Big, chubby, super-smooth scalloped cartoon biscuit silhouette (4-fold symmetric).
func makeScallopedCrackerPath(cx: CGFloat, cy: CGFloat, halfW: CGFloat, halfH: CGFloat, scallopAmp: CGFloat, bumpsPerSide: Int) -> CGPath {
    let p = CGMutablePath()
    let steps = 540
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps)
        let theta = t * CGFloat.pi * 2.0

        let n: CGFloat = 3.8 // extra plump rounded cartoon corners
        let ct = abs(cos(theta))
        let st = abs(sin(theta))
        let denom = pow(pow(ct, n) + pow(st, n), 1.0 / n)
        let baseRx = halfW / max(denom, 0.0001)
        let baseRy = halfH / max(denom, 0.0001)

        let waveFreq = CGFloat(bumpsPerSide * 4)
        let wave = cos(theta * waveFreq)
        let cornerDamp = 0.58 + 0.42 * abs(cos(2.0 * theta))
        let dx = cos(theta) * (baseRx + scallopAmp * wave * cornerDamp)
        let dy = sin(theta) * (baseRy + scallopAmp * wave * cornerDamp)

        let pt = CGPoint(x: cx + dx, y: cy + dy)
        if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
    }
    p.closeSubpath()
    return p
}

// Original tilted peeking Cracker geometry (unchanged!)
func makePeekingCrackerTransform() -> CGAffineTransform {
    var t = CGAffineTransform.identity
    t = t.translatedBy(x: 615, y: 372)
    t = t.rotated(by: 0.20)
    t = t.translatedBy(x: -615, y: -372)
    return t
}

let crackerCenter = CGPoint(x: 615, y: 372)
let baseCrackerRaw = makeScallopedCrackerPath(cx: crackerCenter.x, cy: crackerCenter.y, halfW: 360, halfH: 350, scallopAmp: 22, bumpsPerSide: 4)
var peekingTransform = makePeekingCrackerTransform()
let crackerPath = baseCrackerRaw.copy(using: &peekingTransform)!

let rimRaw = makeScallopedCrackerPath(cx: crackerCenter.x, cy: crackerCenter.y, halfW: 376, halfH: 366, scallopAmp: 22, bumpsPerSide: 4)
let rainbowRimPath = rimRaw.copy(using: &peekingTransform)!

// MARK: - 1. Pre-render Iridescent Rainbow Chromatic Dispersion Rim with Soft Gaussian Blur

let (rimRep, rimCtx) = makeBitmapContext()
rimCtx.saveGState()
rimCtx.addPath(rainbowRimPath)
rimCtx.clip()

let rainbowCols = [
    CGColor(red: 0.46, green: 0.96, blue: 0.72, alpha: 1.0), // Mint top
    CGColor(red: 0.36, green: 0.80, blue: 1.00, alpha: 1.0), // Sky cyan top-right
    CGColor(red: 0.66, green: 0.56, blue: 1.00, alpha: 1.0), // Lavender
    CGColor(red: 1.00, green: 0.62, blue: 0.74, alpha: 1.0), // Pastel pink left
    CGColor(red: 1.00, green: 0.84, blue: 0.42, alpha: 1.0)  // Warm honey gold bottom-left
] as CFArray
if let g = CGGradient(colorsSpace: cs, colors: rainbowCols, locations: [0.0, 0.28, 0.54, 0.78, 1.0]) {
    rimCtx.drawLinearGradient(
        g,
        start: CGPoint(x: 840, y: 740),
        end: CGPoint(x: 240, y: 180),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
}
rimCtx.restoreGState()

let blurredRainbowHalo = gaussianBlur(rep: rimRep, radius: 18)

// MARK: - 2. Final Composition onto Standard macOS/iOS Squircle

let (finalRep, ctx) = makeBitmapContext()
let iconRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let squirclePath = CGPath(roundedRect: iconRect, cornerWidth: 185, cornerHeight: 185, transform: nil)

// Outer subtle Dock shadow
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 34, color: CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.32))
ctx.addPath(squirclePath)
ctx.setFillColor(CGColor(red: 0.14, green: 0.15, blue: 0.17, alpha: 1.0))
ctx.fillPath()
ctx.restoreGState()

// Clip to Apple macOS Squircle
ctx.saveGState()
ctx.addPath(squirclePath)
ctx.clip()

// Sleek Apple Dark Graphite backdrop (unchanged!)
let bgCols = [
    CGColor(red: 0.185, green: 0.192, blue: 0.215, alpha: 1.0),
    CGColor(red: 0.135, green: 0.140, blue: 0.160, alpha: 1.0),
    CGColor(red: 0.105, green: 0.110, blue: 0.128, alpha: 1.0)
] as CFArray
if let g = CGGradient(colorsSpace: cs, colors: bgCols, locations: [0.0, 0.55, 1.0]) {
    ctx.drawLinearGradient(g, start: CGPoint(x: 180, y: 924), end: CGPoint(x: 860, y: 100), options: [])
}

drawSoftBloom(ctx, x: 560, y: 420, r: 420, rgb: (1.00, 0.78, 0.32), alpha: 0.18)
drawSoftBloom(ctx, x: 260, y: 740, r: 280, rgb: (0.45, 0.75, 1.00), alpha: 0.12)

// MARK: - 3. Floating Crisp Glossy AI Sparkles in Top-Left Negative Space (unchanged!)

func drawPlayfulSparkle(_ ctx: CGContext, cx: CGFloat, cy: CGFloat, r: CGFloat, tilt: CGFloat) {
    ctx.saveGState()
    ctx.translateBy(x: cx, y: cy)
    ctx.rotate(by: tilt)
    let p = CGMutablePath()
    let c = r * 0.22
    p.move(to: CGPoint(x: 0, y: r))
    p.addQuadCurve(to: CGPoint(x: r * 0.88, y: 0), control: CGPoint(x: c, y: c))
    p.addQuadCurve(to: CGPoint(x: 0, y: -r), control: CGPoint(x: c, y: -c))
    p.addQuadCurve(to: CGPoint(x: -r * 0.88, y: 0), control: CGPoint(x: -c, y: -c))
    p.addQuadCurve(to: CGPoint(x: 0, y: r), control: CGPoint(x: -c, y: c))
    p.closeSubpath()

    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 24, color: CGColor(red: 0.55, green: 0.82, blue: 1.0, alpha: 0.55))
    ctx.addPath(p)
    ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.98))
    ctx.fillPath()
    ctx.restoreGState()
}

drawPlayfulSparkle(ctx, cx: 268, cy: 752, r: 68, tilt: -0.14)
drawPlayfulSparkle(ctx, cx: 364, cy: 814, r: 28, tilt: 0.12)

// MARK: - 4. Rainbow Chromatic Dispersion Rim + 3D Frosted-Jelly Golden Cracker Mascot (unchanged!)

if let halo = blurredRainbowHalo {
    ctx.saveGState()
    ctx.setAlpha(0.75)
    ctx.draw(halo, in: CGRect(x: 0, y: 0, width: size, height: size))
    ctx.restoreGState()
}

if let rimImg = rimRep.cgImage {
    ctx.saveGState()
    ctx.draw(rimImg, in: CGRect(x: 0, y: 0, width: size, height: size))
    ctx.restoreGState()
}

ctx.saveGState()
ctx.addPath(crackerPath)
ctx.clip()

let crackerCols = [
    CGColor(red: 1.00, green: 0.90, blue: 0.50, alpha: 1.0),
    CGColor(red: 0.99, green: 0.78, blue: 0.28, alpha: 1.0),
    CGColor(red: 0.91, green: 0.60, blue: 0.16, alpha: 1.0)
] as CFArray
if let g = CGGradient(colorsSpace: cs, colors: crackerCols, locations: [0.0, 0.52, 1.0]) {
    ctx.drawLinearGradient(
        g,
        start: CGPoint(x: 340, y: 740),
        end: CGPoint(x: 880, y: 120),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
}

drawSoftBloom(ctx, x: 490, y: 580, r: 340, rgb: (1.00, 0.98, 0.85), alpha: 0.58)
drawSoftBloom(ctx, x: 320, y: 420, r: 210, rgb: (1.00, 0.64, 0.76), alpha: 0.28)
drawSoftBloom(ctx, x: 560, y: 710, r: 220, rgb: (0.48, 0.95, 0.76), alpha: 0.24)
drawSoftBloom(ctx, x: 820, y: 560, r: 200, rgb: (0.42, 0.82, 1.00), alpha: 0.24)

// Glossy jelly top reflection crescent
ctx.saveGState()
ctx.translateBy(x: 560, y: 600)
ctx.rotate(by: 0.20)
let glossRect = CGRect(x: -230, y: -50, width: 460, height: 155)
ctx.addEllipse(in: glossRect)
ctx.clip()
let glossCols = [
    CGColor(red: 1.0, green: 1.0, blue: 0.96, alpha: 0.46),
    CGColor(red: 1.0, green: 0.98, blue: 0.90, alpha: 0.0)
] as CFArray
if let g = CGGradient(colorsSpace: cs, colors: glossCols, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: 105), end: CGPoint(x: 0, y: -50), options: [])
}
ctx.restoreGState()

// D. Iconic Baked Cracker Dimples (unchanged!)
ctx.saveGState()
ctx.concatenate(peekingTransform)

let dimples: [CGPoint] = [
    CGPoint(x: 356, y: 616),
    CGPoint(x: 800, y: 608),
    CGPoint(x: 368, y: 212)
]
for pt in dimples {
    let r: CGFloat = 17
    ctx.setFillColor(CGColor(red: 0.70, green: 0.39, blue: 0.08, alpha: 0.28))
    ctx.fillEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
    ctx.setStrokeColor(CGColor(red: 1.0, green: 0.95, blue: 0.78, alpha: 0.60))
    ctx.setLineWidth(3.0)
    ctx.strokeEllipse(in: CGRect(x: pt.x - r, y: pt.y - r - 2, width: r * 2, height: r * 2))
}

// E. Forward-Facing Eyes Centered Cleanly on the Cracker's Face:
// Left = slightly wider rounded vertical pill (~35% larger than v2); Right = crisp playful "<" wink!
// Positioned squarely in the optical center of the visible peeking biscuit (not gazing up-left at the sparkles!)
let eyeBaselineY: CGFloat = 412

// 1) Left vertical capsule eye
let leftEyeW: CGFloat = 56
let leftEyeH: CGFloat = 152
let leftEyeCX: CGFloat = 498
let leftRect = CGRect(x: leftEyeCX - leftEyeW * 0.5, y: eyeBaselineY - leftEyeH * 0.5, width: leftEyeW, height: leftEyeH)
let leftPath = CGPath(roundedRect: leftRect, cornerWidth: leftEyeW * 0.5, cornerHeight: leftEyeW * 0.5, transform: nil)
ctx.saveGState()
ctx.addPath(leftPath)
ctx.clip()
let eyeCols = [
    CGColor(red: 0.22, green: 0.13, blue: 0.07, alpha: 1.0),
    CGColor(red: 0.14, green: 0.08, blue: 0.04, alpha: 1.0)
] as CFArray
if let g = CGGradient(colorsSpace: cs, colors: eyeCols, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: leftRect.maxY), end: CGPoint(x: 0, y: leftRect.minY), options: [])
}
ctx.restoreGState()

// 2) Right playful "<" wink (balanced stroke weight, wide clean spacing, same horizontal baseline)
let winkStroke: CGFloat = 44
let winkHalfH: CGFloat = 46
let winkApexX: CGFloat = 682
let winkTipX: CGFloat = 750

ctx.saveGState()
let winkPath = CGMutablePath()
winkPath.move(to: CGPoint(x: winkTipX, y: eyeBaselineY + winkHalfH))
winkPath.addLine(to: CGPoint(x: winkApexX, y: eyeBaselineY))
winkPath.addLine(to: CGPoint(x: winkTipX, y: eyeBaselineY - winkHalfH))
ctx.addPath(winkPath)
ctx.setStrokeColor(CGColor(red: 0.17, green: 0.10, blue: 0.05, alpha: 1.0))
ctx.setLineWidth(winkStroke)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.strokePath()
ctx.restoreGState()

ctx.restoreGState() // end peekingTransform
ctx.restoreGState() // end crackerPath clip

// F. Crisp Fine White Specular Highlight Stroke Hugging the Frosted Cracker Edge
ctx.saveGState()
ctx.addPath(crackerPath)
ctx.setStrokeColor(CGColor(red: 1.0, green: 0.98, blue: 0.92, alpha: 0.92))
ctx.setLineWidth(8)
ctx.setLineJoin(.round)
ctx.strokePath()
ctx.restoreGState()

// Delicate top-lit specular glass rim around the macOS squircle
ctx.addPath(squirclePath)
ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.24))
ctx.setLineWidth(5)
ctx.strokePath()

ctx.restoreGState() // end squircle clip

if let png = finalRep.representation(using: .png, properties: [:]) {
    try! png.write(to: URL(fileURLWithPath: outPath))
}
