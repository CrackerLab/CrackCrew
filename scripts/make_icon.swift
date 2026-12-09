import AppKit
import CoreGraphics
import CoreImage

// CrackCrew App Icon — Luminous Apple Pearl-White Edition Preview:
// - Crisp Apple macOS pearl-white squircle (#FFFFFF -> #EFF2F8) with delicate inner rim for Light & Dark Docks
// - Exact same peeking 3D golden-yellow Cracker biscuit + left-pill & right-"<" wink eyes (untouched!)
// - Enhanced vivid pastel-prism chromatic dispersion rim + soft floating elevation shadow so it pops cleanly on white
// - Original twin playful rounded glass-prism sparkles in luminous aurora gradients (Cyan -> Violet -> Coral -> Peach)

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_white_preview.png"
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
        ctx.drawRadialGradient(g, startCenter: CGPoint(x: x, y: y), startRadius: 0, endCenter: CGPoint(x: x, y: y), endRadius: r, options: [])
    }
}

func makeScallopedCrackerPath(cx: CGFloat, cy: CGFloat, halfW: CGFloat, halfH: CGFloat, scallopAmp: CGFloat, bumpsPerSide: Int) -> CGPath {
    let p = CGMutablePath()
    let steps = 540
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps)
        let theta = t * CGFloat.pi * 2.0

        let n: CGFloat = 3.8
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

// Exact original peeking Cracker geometry (unchanged!)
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

let rimRaw = makeScallopedCrackerPath(cx: crackerCenter.x, cy: crackerCenter.y, halfW: 378, halfH: 368, scallopAmp: 22, bumpsPerSide: 4)
let rainbowRimPath = rimRaw.copy(using: &peekingTransform)!

// MARK: - 1. Pre-render Vivid Pastel Prism Rainbow Rim for White Backdrop

let (rimRep, rimCtx) = makeBitmapContext()
rimCtx.saveGState()
rimCtx.addPath(rainbowRimPath)
rimCtx.clip()

let rainbowCols = [
    CGColor(red: 0.24, green: 0.90, blue: 0.68, alpha: 1.0), // Crisp Mint
    CGColor(red: 0.22, green: 0.72, blue: 1.00, alpha: 1.0), // Sky Cyan
    CGColor(red: 0.58, green: 0.46, blue: 1.00, alpha: 1.0), // Iris Violet
    CGColor(red: 1.00, green: 0.48, blue: 0.68, alpha: 1.0), // Coral Pink
    CGColor(red: 1.00, green: 0.78, blue: 0.28, alpha: 1.0)  // Warm Honey Gold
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

// MARK: - 2. Final Composition onto Apple macOS Pearl-White Squircle

let (finalRep, ctx) = makeBitmapContext()
let iconRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let squirclePath = CGPath(roundedRect: iconRect, cornerWidth: 185, cornerHeight: 185, transform: nil)

// Outer subtle Dock shadow
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 34, color: CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.24))
ctx.addPath(squirclePath)
ctx.setFillColor(CGColor(red: 0.98, green: 0.985, blue: 0.995, alpha: 1.0))
ctx.fillPath()
ctx.restoreGState()

// Clip to Apple macOS Squircle
ctx.saveGState()
ctx.addPath(squirclePath)
ctx.clip()

// Luminous Apple Pearl-White frosted backdrop (subtle depth, crisp white feel!)
let bgCols = [
    CGColor(red: 1.000, green: 1.000, blue: 1.000, alpha: 1.0),
    CGColor(red: 0.978, green: 0.982, blue: 0.994, alpha: 1.0),
    CGColor(red: 0.945, green: 0.955, blue: 0.978, alpha: 1.0)
] as CFArray
if let g = CGGradient(colorsSpace: cs, colors: bgCols, locations: [0.0, 0.58, 1.0]) {
    ctx.drawLinearGradient(g, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
}

// Whisper-soft ambient iridescent light wash on pearl-white glass
drawSoftBloom(ctx, x: 280, y: 760, r: 300, rgb: (0.48, 0.76, 1.00), alpha: 0.14)
drawSoftBloom(ctx, x: 230, y: 540, r: 260, rgb: (1.00, 0.62, 0.80), alpha: 0.11)
drawSoftBloom(ctx, x: 560, y: 420, r: 420, rgb: (1.00, 0.82, 0.42), alpha: 0.14)

// MARK: - 3. Original Colorful Aurora-Glass Prism Sparkles (Distinct from any third-party brand logo!)

func drawColorfulPrismSparkle(
    _ ctx: CGContext,
    cx: CGFloat,
    cy: CGFloat,
    r: CGFloat,
    tilt: CGFloat,
    gradientColors: [CGColor],
    glowColor: CGColor
) {
    ctx.saveGState()
    ctx.translateBy(x: cx, y: cy)
    ctx.rotate(by: tilt)

    // Soft playful slightly-plump 4-point gem sparkle silhouette (original CrackCrew geometry)
    let p = CGMutablePath()
    let c = r * 0.27
    p.move(to: CGPoint(x: 0, y: r))
    p.addQuadCurve(to: CGPoint(x: r * 0.90, y: 0), control: CGPoint(x: c, y: c))
    p.addQuadCurve(to: CGPoint(x: 0, y: -r), control: CGPoint(x: c, y: -c))
    p.addQuadCurve(to: CGPoint(x: -r * 0.90, y: 0), control: CGPoint(x: -c, y: -c))
    p.addQuadCurve(to: CGPoint(x: 0, y: r), control: CGPoint(x: -c, y: c))
    p.closeSubpath()

    // Soft luminous colored prism shadow onto the white background
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: glowColor)
    ctx.addPath(p)
    ctx.setFillColor(gradientColors[1])
    ctx.fillPath()
    ctx.restoreGState()

    // Clip and fill with rich iridescent aurora gradient
    ctx.saveGState()
    ctx.addPath(p)
    ctx.clip()
    let locs: [CGFloat] = gradientColors.count == 4 ? [0.0, 0.36, 0.72, 1.0] : [0.0, 0.5, 1.0]
    if let g = CGGradient(colorsSpace: cs, colors: gradientColors as CFArray, locations: locs) {
        ctx.drawLinearGradient(
            g,
            start: CGPoint(x: -r * 0.75, y: r * 0.85),
            end: CGPoint(x: r * 0.80, y: -r * 0.85),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // Tiny frosted-jelly inner specular highlight on upper-left facet
    drawSoftBloom(ctx, x: -r * 0.18, y: r * 0.24, r: r * 0.52, rgb: (1.0, 1.0, 1.0), alpha: 0.45)
    ctx.restoreGState()

    // Crisp hairline white glass edge
    ctx.addPath(p)
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.65))
    ctx.setLineWidth(max(2.0, r * 0.045))
    ctx.setLineJoin(.round)
    ctx.strokePath()

    ctx.restoreGState()
}

// Big primary sparkle: Sky Cyan -> Iris Violet -> Coral Rose -> Warm Sunset Peach
drawColorfulPrismSparkle(
    ctx,
    cx: 266,
    cy: 752,
    r: 72,
    tilt: -0.14,
    gradientColors: [
        CGColor(red: 0.16, green: 0.74, blue: 1.00, alpha: 1.0), // Sky Cyan
        CGColor(red: 0.52, green: 0.42, blue: 1.00, alpha: 1.0), // Iris Violet
        CGColor(red: 1.00, green: 0.38, blue: 0.66, alpha: 1.0), // Coral Rose
        CGColor(red: 1.00, green: 0.68, blue: 0.28, alpha: 1.0)  // Warm Peach
    ],
    glowColor: CGColor(red: 0.58, green: 0.44, blue: 1.00, alpha: 0.36)
)

// Companion secondary sparkle: Mint Emerald -> Sky Azure -> Soft Lavender
drawColorfulPrismSparkle(
    ctx,
    cx: 368,
    cy: 816,
    r: 31,
    tilt: 0.12,
    gradientColors: [
        CGColor(red: 0.18, green: 0.88, blue: 0.72, alpha: 1.0), // Mint
        CGColor(red: 0.24, green: 0.68, blue: 1.00, alpha: 1.0), // Azure
        CGColor(red: 0.62, green: 0.46, blue: 1.00, alpha: 1.0)  // Lavender
    ],
    glowColor: CGColor(red: 0.24, green: 0.72, blue: 1.00, alpha: 0.32)
)

// MARK: - 4. Rainbow Chromatic Dispersion Rim + 3D Frosted-Jelly Golden Cracker Mascot

// Soft elevation shadow beneath cracker so the golden biscuit pops vividly off pearl-white!
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: -10, height: -16), blur: 36, color: CGColor(red: 0.45, green: 0.32, blue: 0.18, alpha: 0.22))
ctx.addPath(rainbowRimPath)
ctx.setFillColor(CGColor(red: 1.0, green: 0.88, blue: 0.55, alpha: 0.85))
ctx.fillPath()
ctx.restoreGState()

if let halo = blurredRainbowHalo {
    ctx.saveGState()
    ctx.setAlpha(0.55)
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
    CGColor(red: 1.00, green: 0.90, blue: 0.48, alpha: 1.0),
    CGColor(red: 0.99, green: 0.77, blue: 0.26, alpha: 1.0),
    CGColor(red: 0.90, green: 0.58, blue: 0.15, alpha: 1.0)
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
drawSoftBloom(ctx, x: 320, y: 420, r: 210, rgb: (1.00, 0.64, 0.76), alpha: 0.26)
drawSoftBloom(ctx, x: 560, y: 710, r: 220, rgb: (0.48, 0.95, 0.76), alpha: 0.22)
drawSoftBloom(ctx, x: 820, y: 560, r: 200, rgb: (0.42, 0.82, 1.00), alpha: 0.22)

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

// D. Baked Cracker Dimples + Exact Forward-Facing Eyes (untouched!)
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

let eyeBaselineY: CGFloat = 412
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

// F. Crisp White Specular Highlight Stroke Hugging the Frosted Cracker Edge
ctx.saveGState()
ctx.addPath(crackerPath)
ctx.setStrokeColor(CGColor(red: 1.0, green: 0.99, blue: 0.95, alpha: 0.96))
ctx.setLineWidth(8)
ctx.setLineJoin(.round)
ctx.strokePath()
ctx.restoreGState()

// Delicate crisp edge stroke around the pearl-white macOS squircle (so it stands out cleanly on Light Mode too!)
ctx.addPath(squirclePath)
ctx.setStrokeColor(CGColor(red: 0.08, green: 0.10, blue: 0.18, alpha: 0.09))
ctx.setLineWidth(4)
ctx.strokePath()

ctx.restoreGState() // end squircle clip

if let png = finalRep.representation(using: .png, properties: [:]) {
    try! png.write(to: URL(fileURLWithPath: outPath))
}
