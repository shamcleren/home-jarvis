import CoreGraphics
import CoreText
import Foundation
import ImageIO
import JarvisLink
import UniformTypeIdentifiers

// MARK: - Mac Floating Canvas Display Mode & Persistence

/// Display mode for the native macOS floating canvas panel:
/// - `card`: floating frosted card ideal for AI artwork, 0ms vector cards, and iPhone projections;
/// - `transparentOverlay`: full-screen borderless transparent screen annotation layer with click-through toggle.
public enum MacCanvasDisplayMode: String, CaseIterable, Codable, Sendable {
    case card
    case transparentOverlay

    public static let preferenceKey = "jarvis.canvas.defaultMode"

    public var label: String {
        switch self {
        case .card: "卡片画板"
        case .transparentOverlay: "全局透明叠加"
        }
    }

    public var shortLabel: String {
        switch self {
        case .card: "卡片"
        case .transparentOverlay: "全局透明"
        }
    }

    public static func load(from defaults: UserDefaults = .standard) -> MacCanvasDisplayMode {
        guard let raw = defaults.string(forKey: preferenceKey),
              let mode = MacCanvasDisplayMode(rawValue: raw) else {
            return .card
        }
        return mode
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.preferenceKey)
    }

    public static func parse(_ raw: String?) -> MacCanvasDisplayMode? {
        guard let raw else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return nil }
        switch clean {
        case "transparentoverlay", "transparent_overlay", "transparent", "overlay",
             "全局透明", "全局透明模式", "全局透明叠加", "全局置顶透明", "透明叠加", "透明模式", "透明画板", "屏幕批注", "透明批注":
            return .transparentOverlay
        case "card", "floating", "floating_card", "window",
             "卡片", "卡片模式", "卡片画板", "浮动卡片", "普通画板", "窗口画板":
            return .card
        default:
            if clean.contains("透明") || clean.contains("overlay") || clean.contains("屏幕批注") || clean.contains("全屏批注") {
                return .transparentOverlay
            }
            if clean.contains("卡片") || clean.contains("card") || clean.contains("普通画板") || clean.contains("窗口画板") {
                return .card
            }
            return nil
        }
    }
}

// MARK: - Declarative Native Mac Canvas Sketch Model

public enum CanvasSketch {
    public enum Action: String, CaseIterable, Codable, Sendable {
        case draw
        case showLast = "show_last"
        case close

        public var label: String {
            switch self {
            case .draw: "绘制悬浮画板"
            case .showLast: "投屏最近图片"
            case .close: "关闭悬浮画板"
            }
        }
    }

    public enum Theme: String, CaseIterable, Codable, Sendable {
        case midnight
        case cream
        case paper
        case slate

        public static func parse(_ raw: String?) -> Theme {
            guard let raw else { return .midnight }
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cream", "warm", "暖色", "米色": return .cream
            case "paper", "light", "white", "白底", "浅色": return .paper
            case "slate", "gray", "grey", "深灰": return .slate
            default: return .midnight
            }
        }
    }

    public struct Point: Codable, Equatable, Sendable {
        public let x: Double
        public let y: Double

        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }

        public var isValid: Bool {
            x.isFinite && y.isFinite && (0.0...1.0).contains(x) && (0.0...1.0).contains(y)
        }
    }

    public struct Shape: Codable, Equatable, Sendable {
        public enum Kind: String, CaseIterable, Codable, Sendable {
            case star
            case heart
            case circle
            case rect
            case arrow
            case polyline
            case line
            case text
        }

        public let kind: Kind
        public let x: Double?
        public let y: Double?
        public let width: Double?
        public let height: Double?
        public let radius: Double?
        public let toX: Double?
        public let toY: Double?
        public let points: [Point]?
        public let text: String?
        public let color: String?
        public let fill: Bool?
        public let lineWidth: Double?
        public let fontSize: Double?

        public init(
            kind: Kind,
            x: Double? = nil,
            y: Double? = nil,
            width: Double? = nil,
            height: Double? = nil,
            radius: Double? = nil,
            toX: Double? = nil,
            toY: Double? = nil,
            points: [Point]? = nil,
            text: String? = nil,
            color: String? = nil,
            fill: Bool? = nil,
            lineWidth: Double? = nil,
            fontSize: Double? = nil
        ) {
            self.kind = kind
            self.x = x
            self.y = y
            self.width = width
            self.height = height
            self.radius = radius
            self.toX = toX
            self.toY = toY
            self.points = points
            self.text = text
            self.color = color
            self.fill = fill
            self.lineWidth = lineWidth
            self.fontSize = fontSize
        }

        public func validate() throws {
            func checkUnit(_ value: Double?, name: String) throws {
                guard let value else { return }
                guard value.isFinite, (0.0...1.0).contains(value) else {
                    throw Problem.message("画板图形坐标 \(name) 超出 0~1 有效范围，已安全拦截。")
                }
            }
            func checkSpan(_ value: Double?, name: String, maxVal: Double) throws {
                guard let value else { return }
                guard value.isFinite, value > 0.0, value <= maxVal else {
                    throw Problem.message("画板图形尺寸 \(name) 超出有效范围，已安全拦截。")
                }
            }

            try checkUnit(x, name: "x")
            try checkUnit(y, name: "y")
            try checkUnit(toX, name: "toX")
            try checkUnit(toY, name: "toY")
            try checkSpan(width, name: "width", maxVal: 1.0)
            try checkSpan(height, name: "height", maxVal: 1.0)
            try checkSpan(radius, name: "radius", maxVal: 0.5)

            if let lw = lineWidth {
                guard lw.isFinite, (1.0...24.0).contains(lw) else {
                    throw Problem.message("画板线条粗细超出 1~24 有效范围。")
                }
            }
            if let fs = fontSize {
                guard fs.isFinite, (12.0...120.0).contains(fs) else {
                    throw Problem.message("画板字号超出 12~120 有效范围。")
                }
            }

            switch kind {
            case .polyline:
                guard let pts = points, (2...64).contains(pts.count) else {
                    throw Problem.message("折线需要 2 到 64 个有效坐标点。")
                }
                for pt in pts {
                    guard pt.isValid else {
                        throw Problem.message("折线包含超出 0~1 范围的非法坐标点。")
                    }
                }
            case .line, .arrow:
                guard x != nil, y != nil, toX != nil, toY != nil else {
                    throw Problem.message("线段或箭头缺少起点或终点坐标。")
                }
            case .text:
                let clean = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty, clean.count <= 120,
                      !clean.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    throw Problem.message("画板文字内容为空或包含非法字符。")
                }
            case .star, .heart, .circle, .rect:
                break
            }
        }

        /// Lossy per-element decoder for LLM-supplied shape dictionaries.
        /// Normalizes common field aliases (`type`/`cx`/`cy`/`r`/`x1`/`y1`/`x2`/`y2`) and skips only individual
        /// malformed items rather than silently discarding the entire shapes array.
        public static func decodeLossy(from rawArray: [[String: Any]]) -> (shapes: [Shape], droppedCount: Int) {
            var validShapes = [Shape]()
            var dropped = 0
            validShapes.reserveCapacity(min(rawArray.count, Spec.maxShapes))

            func num(_ dict: [String: Any], _ keys: [String]) -> Double? {
                for key in keys {
                    if let d = dict[key] as? Double, d.isFinite { return d }
                    if let i = dict[key] as? Int { return Double(i) }
                    if let n = dict[key] as? NSNumber {
                        let d = n.doubleValue
                        if d.isFinite { return d }
                    }
                    if let s = dict[key] as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)), d.isFinite {
                        return d
                    }
                }
                return nil
            }

            func clampUnit(_ value: Double?) -> Double? {
                guard let value else { return nil }
                return min(1.0, max(0.0, value))
            }

            func clampSpan(_ value: Double?, maxVal: Double) -> Double? {
                guard let value, value > 0 else { return nil }
                return min(maxVal, max(0.01, value))
            }

            for item in rawArray.prefix(Spec.maxShapes) {
                let rawKind = ((item["kind"] as? String) ?? (item["type"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let normalizedKind: Kind?
                switch rawKind {
                case "star", "星星", "五角星": normalizedKind = .star
                case "heart", "爱心", "心形": normalizedKind = .heart
                case "circle", "圆", "圆形", "ellipse": normalizedKind = .circle
                case "rect", "rectangle", "box", "矩形", "方框": normalizedKind = .rect
                case "arrow", "箭头": normalizedKind = .arrow
                case "line", "直线", "线段": normalizedKind = .line
                case "polyline", "path", "polygon", "折线": normalizedKind = .polyline
                case "text", "label", "文字": normalizedKind = .text
                default: normalizedKind = Kind(rawValue: rawKind)
                }
                guard let kind = normalizedKind else {
                    dropped += 1
                    continue
                }

                let x = clampUnit(num(item, ["x", "cx", "x1", "startX", "start_x"]))
                let y = clampUnit(num(item, ["y", "cy", "y1", "startY", "start_y"]))
                let toX = clampUnit(num(item, ["toX", "to_x", "x2", "endX", "end_x"]))
                let toY = clampUnit(num(item, ["toY", "to_y", "y2", "endY", "end_y"]))
                let width = clampSpan(num(item, ["width", "w"]), maxVal: 1.0)
                let height = clampSpan(num(item, ["height", "h"]), maxVal: 1.0)
                let radius = clampSpan(num(item, ["radius", "r"]), maxVal: 0.5)
                let lineWidth = num(item, ["lineWidth", "line_width", "strokeWidth", "stroke_width"]).map { min(24.0, max(1.0, $0)) }
                let fontSize = num(item, ["fontSize", "font_size"]).map { min(120.0, max(12.0, $0)) }
                let color = (item["color"] as? String ?? item["stroke"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let fill = item["fill"] as? Bool
                let text = (item["text"] as? String ?? item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

                var parsedPoints: [Point]?
                if let rawPts = item["points"] as? [Any] {
                    var pts = [Point]()
                    for p in rawPts.prefix(64) {
                        if let pDict = p as? [String: Any],
                           let px = clampUnit(num(pDict, ["x"])),
                           let py = clampUnit(num(pDict, ["y"])) {
                            pts.append(Point(x: px, y: py))
                        } else if let pArr = p as? [Any], pArr.count >= 2 {
                            let arrDict: [String: Any] = ["x": pArr[0], "y": pArr[1]]
                            if let px = clampUnit(num(arrDict, ["x"])),
                               let py = clampUnit(num(arrDict, ["y"])) {
                                pts.append(Point(x: px, y: py))
                            }
                        }
                    }
                    if !pts.isEmpty { parsedPoints = pts }
                }

                let candidate = Shape(
                    kind: kind,
                    x: x,
                    y: y,
                    width: width,
                    height: height,
                    radius: radius,
                    toX: toX,
                    toY: toY,
                    points: parsedPoints,
                    text: text,
                    color: color,
                    fill: fill,
                    lineWidth: lineWidth,
                    fontSize: fontSize
                )
                if (try? candidate.validate()) != nil {
                    validShapes.append(candidate)
                } else {
                    dropped += 1
                }
            }
            if rawArray.count > Spec.maxShapes {
                dropped += (rawArray.count - Spec.maxShapes)
            }
            return (validShapes, dropped)
        }

        public static func decodeLossy(from rawObject: Any?) -> (shapes: [Shape], droppedCount: Int) {
            guard let array = rawObject as? [Any] else { return ([], 0) }
            var dicts = [[String: Any]]()
            var nonDictDropped = 0
            for element in array {
                if let dict = element as? [String: Any] {
                    dicts.append(dict)
                } else {
                    nonDictDropped += 1
                }
            }
            let result = decodeLossy(from: dicts)
            return (result.shapes, result.droppedCount + nonDictDropped)
        }
    }

    /// Pure geometry helper ensuring PencilKit / AppKit freehand annotations align precisely with base images
    /// without cropping strokes drawn near edges.
    public enum SketchCoordinateMapper {
        public static func aspectFitRect(imageSize: CGSize, in bounds: CGSize) -> CGRect {
            guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
                return CGRect(origin: .zero, size: bounds)
            }
            let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
            let w = imageSize.width * scale
            let h = imageSize.height * scale
            return CGRect(x: (bounds.width - w) / 2.0, y: (bounds.height - h) / 2.0, width: w, height: h)
        }

        /// Computes the exact source capture rect covering both the image frame and any strokes drawn at/beyond edges,
        /// plus destination rect for the base image inside the expanded output canvas so zero ink is clipped.
        public static func compositeLayout(
            baseImageSize: CGSize,
            canvasSize: CGSize,
            strokeBounds: CGRect,
            maxOutputDimension: CGFloat = 1440
        ) -> (sourceRect: CGRect, outputSize: CGSize, imageDrawRect: CGRect, renderScale: CGFloat) {
            let safeCanvas = CGSize(width: max(1, canvasSize.width), height: max(1, canvasSize.height))
            let fitRect = aspectFitRect(imageSize: baseImageSize, in: safeCanvas)
            let canvasBounds = CGRect(origin: .zero, size: safeCanvas)

            // Expand sourceRect within canvas bounds to include edge strokes so annotations at borders are never cropped.
            let combined: CGRect
            if !strokeBounds.isEmpty && !strokeBounds.isNull {
                let paddedStrokes = strokeBounds.insetBy(dx: -4, dy: -4).intersection(canvasBounds)
                combined = paddedStrokes.isNull ? fitRect : fitRect.union(paddedStrokes)
            } else {
                combined = fitRect
            }

            let baseScale = max(baseImageSize.width / max(1, fitRect.width), baseImageSize.height / max(1, fitRect.height))
            let rawOutW = combined.width * baseScale
            let rawOutH = combined.height * baseScale
            let longest = max(rawOutW, rawOutH)
            let clampFactor = longest > maxOutputDimension ? (maxOutputDimension / longest) : 1.0
            let effectiveScale = baseScale * clampFactor

            let outputSize = CGSize(
                width: max(1, (combined.width * effectiveScale).rounded()),
                height: max(1, (combined.height * effectiveScale).rounded())
            )
            let imageDrawRect = CGRect(
                x: (fitRect.minX - combined.minX) * effectiveScale,
                y: (fitRect.minY - combined.minY) * effectiveScale,
                width: fitRect.width * effectiveScale,
                height: fitRect.height * effectiveScale
            )
            return (combined, outputSize, imageDrawRect, max(1.0, effectiveScale))
        }
    }

    public struct Spec: Codable, Equatable, Sendable {
        public static let defaultWidth = 1024
        public static let defaultHeight = 768
        public static let maxShapes = 40

        public let title: String?
        public let body: String?
        public let theme: Theme
        public let width: Int
        public let height: Int
        public let shapes: [Shape]

        public init(
            title: String? = nil,
            body: String? = nil,
            theme: Theme = .midnight,
            width: Int = Spec.defaultWidth,
            height: Int = Spec.defaultHeight,
            shapes: [Shape] = []
        ) {
            let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanBody = body?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.title = (cleanTitle?.isEmpty == false) ? String(cleanTitle!.prefix(60)) : nil
            self.body = (cleanBody?.isEmpty == false) ? String(cleanBody!.prefix(300)) : nil
            self.theme = theme
            self.width = max(320, min(1600, width))
            self.height = max(240, min(1200, height))
            self.shapes = shapes
        }

        public func validated() throws -> Spec {
            let hasTitle = title.map { !$0.isEmpty } ?? false
            let hasBody = body.map { !$0.isEmpty } ?? false
            guard hasTitle || hasBody || !shapes.isEmpty else {
                throw Problem.message("画板内容为空，请指定要绘制的图形或文字。")
            }
            if let title, containsIllegalControlChars(title) {
                throw Problem.message("画板标题包含非法控制字符。")
            }
            if let body, containsIllegalControlChars(body) {
                throw Problem.message("画板正文包含非法控制字符。")
            }
            guard shapes.count <= Self.maxShapes else {
                throw Problem.message("单次绘制图形过多（最多 \(Self.maxShapes) 个），请简化一下。")
            }
            for shape in shapes {
                try shape.validate()
            }
            return self
        }

        public func encodedJSON() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(self)
            return String(decoding: data, as: UTF8.self)
        }

        public static func decode(from json: String) throws -> Spec {
            guard let data = json.data(using: .utf8),
                  let spec = try? JSONDecoder().decode(Spec.self, from: data) else {
                throw Problem.message("无法解析画板绘制参数。")
            }
            return try spec.validated()
        }

        private func containsIllegalControlChars(_ raw: String) -> Bool {
            raw.unicodeScalars.contains { scalar in
                guard CharacterSet.controlCharacters.contains(scalar) else { return false }
                return scalar != "\n" && scalar != "\r" && scalar != "\t"
            }
        }
    }

    public struct RenderedResult: Equatable, Sendable {
        public let data: Data
        public let mimeType: String
        public let filename: String
        public let width: Int
        public let height: Int
        public let caption: String
        public let attachment: MediaAttachment
        public let renderMs: Int
    }
}

// MARK: - Compile-Time ExecutionPolicy Token for `mac_canvas`

public struct MacCanvasApproval: Equatable, Sendable {
    public let action: CanvasSketch.Action
    public let spec: CanvasSketch.Spec?
    public let rawUtterance: String

    init(action: CanvasSketch.Action, spec: CanvasSketch.Spec?, rawUtterance: String) {
        self.action = action
        self.spec = spec
        self.rawUtterance = rawUtterance
    }
}

public enum MacCanvasDecision: Equatable, Sendable {
    case allow(MacCanvasApproval)
    case deny(message: String)
}

// MARK: - Pure Native CoreGraphics + CoreText Zero-Latency Renderer (< 50 ms)

public enum CanvasSketchRenderer {
    public static let maxOutputBytes = 2 * 1024 * 1024

    public static func render(_ rawSpec: CanvasSketch.Spec) throws -> CanvasSketch.RenderedResult {
        let started = ContinuousClock.now
        let spec = try rawSpec.validated()
        let w = spec.width
        let h = spec.height
        let wf = CGFloat(w)
        let hf = CGFloat(h)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw Problem.message("无法创建原生画板渲染上下文。")
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.interpolationQuality = .high

        let palette = themePalette(spec.theme)

        // 1. Background gradient & subtle framed card border
        if let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [palette.bgTop, palette.bgBottom] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: hf),
                end: CGPoint(x: wf, y: 0),
                options: []
            )
        } else {
            ctx.setFillColor(palette.bgTop)
            ctx.fill(CGRect(x: 0, y: 0, width: wf, height: hf))
        }

        let inset: CGFloat = 24
        let cardRect = CGRect(x: inset, y: inset, width: wf - inset * 2, height: hf - inset * 2)
        let borderPath = CGPath(roundedRect: cardRect, cornerWidth: 28, cornerHeight: 28, transform: nil)
        ctx.saveGState()
        ctx.addPath(borderPath)
        ctx.setStrokeColor(palette.border)
        ctx.setLineWidth(2.0)
        ctx.strokePath()
        ctx.restoreGState()

        // 2. Vector shapes (normalized top-left coordinates 0...1 mapped into Cocoa bottom-left CGContext)
        for shape in spec.shapes {
            drawShape(shape, in: ctx, width: wf, height: hf, palette: palette)
        }

        // 3. Crisp CoreText Chinese title & body typography
        let hasShapes = !spec.shapes.isEmpty
        if let title = spec.title {
            let titleFontSize: CGFloat = hasShapes ? 44 : (spec.body == nil ? 64 : 52)
            let titleRect: CGRect
            if hasShapes {
                titleRect = CGRect(x: 56, y: hf - 126, width: wf - 112, height: 74)
            } else if spec.body == nil {
                titleRect = CGRect(x: 64, y: hf * 0.34, width: wf - 128, height: hf * 0.34)
            } else {
                titleRect = CGRect(x: 64, y: hf - 196, width: wf - 128, height: 112)
            }
            drawWrappedText(
                title,
                in: ctx,
                rect: titleRect,
                fontSize: titleFontSize,
                weight: .bold,
                color: palette.title,
                centered: !hasShapes || spec.body == nil
            )
        }

        if let body = spec.body {
            let bodyFontSize: CGFloat = hasShapes ? 28 : (body.count <= 24 ? 46 : 34)
            let bodyRect: CGRect
            if hasShapes {
                bodyRect = CGRect(x: 64, y: 66, width: wf - 128, height: 118)
            } else if spec.title != nil {
                bodyRect = CGRect(x: 64, y: 92, width: wf - 128, height: hf - 310)
            } else {
                bodyRect = CGRect(x: 64, y: hf * 0.22, width: wf - 128, height: hf * 0.56)
            }
            drawWrappedText(
                body,
                in: ctx,
                rect: bodyRect,
                fontSize: bodyFontSize,
                weight: .medium,
                color: palette.body,
                centered: body.count <= 42
            )
        }

        // Subtle footer label
        drawWrappedText(
            "Home Jarvis · 本地原生画板",
            in: ctx,
            rect: CGRect(x: 44, y: 30, width: wf - 88, height: 24),
            fontSize: 15,
            weight: .regular,
            color: palette.subtle,
            centered: false
        )

        guard let cgImage = ctx.makeImage() else {
            throw Problem.message("无法生成画板图像。")
        }

        let stamp = timestampTag()
        let encodedPNG = try encodeImage(cgImage, type: UTType.png.identifier, quality: nil)
        let finalData: Data
        let mime: String
        let ext: String
        if encodedPNG.count <= maxOutputBytes {
            finalData = encodedPNG
            mime = "image/png"
            ext = "png"
        } else {
            let encodedJPEG = try encodeImage(cgImage, type: UTType.jpeg.identifier, quality: 0.85)
            guard encodedJPEG.count <= maxOutputBytes else {
                throw Problem.message("画板输出体积超过 2 MB 上限。")
            }
            finalData = encodedJPEG
            mime = "image/jpeg"
            ext = "jpg"
        }

        let caption = spec.title ?? spec.body.map { String($0.prefix(24)) } ?? "Mac 本地画板 · \(w)×\(h)"
        let filename = "jarvis-canvas-\(stamp).\(ext)"
        let attachment = try MediaAttachment.validated(
            kind: .image,
            filename: filename,
            mimeType: mime,
            data: finalData,
            caption: caption
        )
        let comps = started.duration(to: .now).components
        let ms = Int(max(0, comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000))
        return CanvasSketch.RenderedResult(
            data: finalData,
            mimeType: mime,
            filename: filename,
            width: w,
            height: h,
            caption: caption,
            attachment: attachment,
            renderMs: ms
        )
    }

    // MARK: - Drawing Primitives

    private struct ThemePalette {
        let bgTop: CGColor
        let bgBottom: CGColor
        let border: CGColor
        let title: CGColor
        let body: CGColor
        let subtle: CGColor
        let accent: CGColor
    }

    private static func themePalette(_ theme: CanvasSketch.Theme) -> ThemePalette {
        switch theme {
        case .midnight:
            return ThemePalette(
                bgTop: rgba(0.05, 0.10, 0.17, 1.0),
                bgBottom: rgba(0.02, 0.05, 0.09, 1.0),
                border: rgba(0.39, 0.96, 0.89, 0.25),
                title: rgba(0.96, 0.99, 1.0, 1.0),
                body: rgba(0.84, 0.93, 0.96, 1.0),
                subtle: rgba(0.55, 0.67, 0.75, 0.75),
                accent: rgba(0.39, 0.96, 0.89, 1.0)
            )
        case .cream:
            return ThemePalette(
                bgTop: rgba(0.99, 0.97, 0.92, 1.0),
                bgBottom: rgba(0.95, 0.91, 0.84, 1.0),
                border: rgba(0.78, 0.66, 0.50, 0.35),
                title: rgba(0.16, 0.13, 0.10, 1.0),
                body: rgba(0.26, 0.22, 0.18, 1.0),
                subtle: rgba(0.50, 0.44, 0.38, 0.8),
                accent: rgba(0.88, 0.52, 0.18, 1.0)
            )
        case .paper:
            return ThemePalette(
                bgTop: rgba(0.99, 0.99, 1.0, 1.0),
                bgBottom: rgba(0.94, 0.96, 0.98, 1.0),
                border: rgba(0.18, 0.28, 0.42, 0.18),
                title: rgba(0.08, 0.12, 0.18, 1.0),
                body: rgba(0.18, 0.24, 0.32, 1.0),
                subtle: rgba(0.45, 0.52, 0.60, 0.8),
                accent: rgba(0.12, 0.52, 0.88, 1.0)
            )
        case .slate:
            return ThemePalette(
                bgTop: rgba(0.14, 0.16, 0.20, 1.0),
                bgBottom: rgba(0.09, 0.10, 0.13, 1.0),
                border: rgba(1.0, 1.0, 1.0, 0.16),
                title: rgba(0.98, 0.98, 0.99, 1.0),
                body: rgba(0.84, 0.87, 0.91, 1.0),
                subtle: rgba(0.60, 0.64, 0.70, 0.75),
                accent: rgba(0.98, 0.78, 0.28, 1.0)
            )
        }
    }

    private static func drawShape(
        _ shape: CanvasSketch.Shape,
        in ctx: CGContext,
        width wf: CGFloat,
        height hf: CGFloat,
        palette: ThemePalette
    ) {
        let color = resolveColor(shape.color, fallback: palette.accent)
        let lw = CGFloat(shape.lineWidth ?? 5.0)
        let shouldFill = shape.fill ?? true
        let minDim = min(wf, hf)

        func pt(_ nx: Double, _ ny: Double) -> CGPoint {
            CGPoint(x: CGFloat(nx) * wf, y: (1.0 - CGFloat(ny)) * hf)
        }

        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(lw)
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)

        switch shape.kind {
        case .star:
            let center = pt(shape.x ?? 0.5, shape.y ?? 0.5)
            let outerR = CGFloat(shape.radius ?? 0.22) * minDim
            let innerR = outerR * 0.42
            let path = CGMutablePath()
            for i in 0..<10 {
                let angle = CGFloat.pi / 2.0 + CGFloat(i) * (.pi / 5.0)
                let r = i.isMultiple(of: 2) ? outerR : innerR
                let p = CGPoint(x: center.x + r * cos(angle), y: center.y + r * sin(angle))
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            path.closeSubpath()
            ctx.addPath(path)
            if shouldFill {
                ctx.setShadow(offset: CGSize(width: 0, height: 0), blur: outerR * 0.22, color: color.copy(alpha: 0.55))
                ctx.fillPath()
            } else {
                ctx.strokePath()
            }

        case .heart:
            let center = pt(shape.x ?? 0.5, shape.y ?? 0.52)
            let size = CGFloat(shape.radius ?? 0.20) * minDim
            let path = CGMutablePath()
            let bottom = CGPoint(x: center.x, y: center.y - size * 0.85)
            let topDip = CGPoint(x: center.x, y: center.y + size * 0.35)
            path.move(to: bottom)
            path.addCurve(
                to: topDip,
                control1: CGPoint(x: center.x - size * 1.25, y: center.y - size * 0.05),
                control2: CGPoint(x: center.x - size * 0.85, y: center.y + size * 1.15)
            )
            path.addCurve(
                to: bottom,
                control1: CGPoint(x: center.x + size * 0.85, y: center.y + size * 1.15),
                control2: CGPoint(x: center.x + size * 1.25, y: center.y - size * 0.05)
            )
            path.closeSubpath()
            ctx.addPath(path)
            if shouldFill {
                ctx.setShadow(offset: CGSize(width: 0, height: 0), blur: size * 0.18, color: color.copy(alpha: 0.45))
                ctx.fillPath()
            } else {
                ctx.strokePath()
            }

        case .circle:
            let center = pt(shape.x ?? 0.5, shape.y ?? 0.5)
            let r = CGFloat(shape.radius ?? 0.18) * minDim
            let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
            if shouldFill {
                ctx.fillEllipse(in: rect)
            } else {
                ctx.strokeEllipse(in: rect)
            }

        case .rect:
            let w = CGFloat(shape.width ?? 0.35) * wf
            let h = CGFloat(shape.height ?? 0.25) * hf
            let center = pt(shape.x ?? 0.5, shape.y ?? 0.5)
            let rect = CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
            let path = CGPath(roundedRect: rect, cornerWidth: 16, cornerHeight: 16, transform: nil)
            ctx.addPath(path)
            if shouldFill {
                ctx.fillPath()
            } else {
                ctx.strokePath()
            }

        case .line:
            let p1 = pt(shape.x ?? 0.2, shape.y ?? 0.5)
            let p2 = pt(shape.toX ?? 0.8, shape.toY ?? 0.5)
            ctx.move(to: p1)
            ctx.addLine(to: p2)
            ctx.strokePath()

        case .arrow:
            let p1 = pt(shape.x ?? 0.2, shape.y ?? 0.5)
            let p2 = pt(shape.toX ?? 0.8, shape.toY ?? 0.5)
            ctx.move(to: p1)
            ctx.addLine(to: p2)
            ctx.strokePath()
            let angle = atan2(p2.y - p1.y, p2.x - p1.x)
            let headLen = max(16.0, lw * 3.8)
            let spread: CGFloat = .pi / 6.0
            let left = CGPoint(x: p2.x - headLen * cos(angle - spread), y: p2.y - headLen * sin(angle - spread))
            let right = CGPoint(x: p2.x - headLen * cos(angle + spread), y: p2.y - headLen * sin(angle + spread))
            ctx.move(to: left)
            ctx.addLine(to: p2)
            ctx.addLine(to: right)
            ctx.strokePath()

        case .polyline:
            guard let pts = shape.points, pts.count >= 2 else { return }
            let mapped = pts.map { pt($0.x, $0.y) }
            ctx.move(to: mapped[0])
            for next in mapped.dropFirst() {
                ctx.addLine(to: next)
            }
            ctx.strokePath()

        case .text:
            guard let raw = shape.text, !raw.isEmpty else { return }
            let p = pt(shape.x ?? 0.5, shape.y ?? 0.5)
            let fs = CGFloat(shape.fontSize ?? 32.0)
            let boxW = CGFloat(shape.width ?? 0.7) * wf
            let boxH = CGFloat(shape.height ?? 0.2) * hf
            let rect = CGRect(x: p.x - boxW / 2, y: p.y - boxH / 2, width: boxW, height: boxH)
            drawWrappedText(raw, in: ctx, rect: rect, fontSize: fs, weight: .semibold, color: color, centered: true)
        }
    }

    private enum TextWeight { case regular, medium, semibold, bold }

    private static func drawWrappedText(
        _ text: String,
        in ctx: CGContext,
        rect: CGRect,
        fontSize: CGFloat,
        weight: TextWeight,
        color: CGColor,
        centered: Bool
    ) {
        let fontName: CFString = switch weight {
        case .bold: "PingFangSC-Semibold" as CFString
        case .semibold: "PingFangSC-Medium" as CFString
        case .medium: "PingFangSC-Regular" as CFString
        case .regular: "PingFangSC-Regular" as CFString
        }
        let font = CTFontCreateWithName(fontName, fontSize, nil)

        var alignment: CTTextAlignment = centered ? .center : .left
        var lineSpacing: CGFloat = fontSize * 0.26
        let paragraphStyle = withUnsafePointer(to: &alignment) { alignPtr in
            withUnsafePointer(to: &lineSpacing) { spacePtr in
                let settings = [
                    CTParagraphStyleSetting(
                        spec: .alignment,
                        valueSize: MemoryLayout<CTTextAlignment>.size,
                        value: alignPtr
                    ),
                    CTParagraphStyleSetting(
                        spec: .lineSpacingAdjustment,
                        valueSize: MemoryLayout<CGFloat>.size,
                        value: spacePtr
                    )
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            }
        }

        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
            kCTParagraphStyleAttributeName: paragraphStyle
        ]
        guard let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary) else {
            return
        }
        let framesetter = CTFramesetterCreateWithAttributedString(attrStr)
        let path = CGPath(rect: rect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        ctx.saveGState()
        ctx.textMatrix = .identity
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }

    private static func resolveColor(_ raw: String?, fallback: CGColor) -> CGColor {
        guard let raw else { return fallback }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch clean {
        case "gold", "yellow", "金色", "黄色", "金": return rgba(1.0, 0.84, 0.24, 1.0)
        case "cyan", "aqua", "青色", "蓝绿": return rgba(0.39, 0.96, 0.89, 1.0)
        case "coral", "orange", "橙色", "珊瑚": return rgba(1.0, 0.56, 0.30, 1.0)
        case "red", "crimson", "红色", "红": return rgba(0.98, 0.32, 0.36, 1.0)
        case "pink", "粉色", "粉": return rgba(1.0, 0.48, 0.72, 1.0)
        case "green", "mint", "绿色", "绿": return rgba(0.32, 0.88, 0.56, 1.0)
        case "blue", "sky", "蓝色", "蓝": return rgba(0.34, 0.68, 1.0, 1.0)
        case "purple", "violet", "紫色", "紫": return rgba(0.72, 0.50, 1.0, 1.0)
        case "white", "白色", "白": return rgba(0.98, 0.99, 1.0, 1.0)
        case "ink", "black", "黑色", "黑": return rgba(0.08, 0.11, 0.15, 1.0)
        default:
            if clean.hasPrefix("#"), clean.count == 7, let hex = UInt32(clean.dropFirst(), radix: 16) {
                let r = CGFloat((hex >> 16) & 0xFF) / 255.0
                let g = CGFloat((hex >> 8) & 0xFF) / 255.0
                let b = CGFloat(hex & 0xFF) / 255.0
                return rgba(r, g, b, 1.0)
            }
            return fallback
        }
    }

    private static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> CGColor {
        CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [r, g, b, a])!
    }

    private static func encodeImage(_ image: CGImage, type: String, quality: Double?) throws -> Data {
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(buffer as CFMutableData, type as CFString, 1, nil) else {
            throw Problem.message("无法初始化原生图像编码器。")
        }
        var props: [CFString: Any] = [:]
        if let quality {
            props[kCGImageDestinationLossyCompressionQuality] = quality
        }
        CGImageDestinationAddImage(dest, image, props.isEmpty ? nil : (props as CFDictionary))
        guard CGImageDestinationFinalize(dest) else {
            throw Problem.message("原生画板图像编码失败。")
        }
        return buffer as Data
    }

    private static func timestampTag() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}

// MARK: - Deterministic Offline Intent Parser for Native Mac Canvas & Sketch Display

public enum CanvasSketchParser {
    public enum Intent: Equatable, Sendable {
        case close
        case showLastOnMac
        case drawLocal(CanvasSketch.Spec, summary: String)
    }

    private static let macDisplayMarkers = [
        "在mac上", "在mac屏幕", "在电脑上", "在电脑屏幕", "在屏幕上", "在桌面上",
        "显示在mac", "显示在电脑", "显示在屏幕", "投到mac", "投屏到mac", "放到mac",
        "画板上", "在画板"
    ]

    /// True when the utterance asks to display an image/drawing on the Mac floating canvas.
    public static func wantsDisplayOnMac(_ raw: String) -> Bool {
        let compact = raw.lowercased().filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        if ExecutionPolicy.isCanvasSuppressedByUtterance(raw) { return false }
        return macDisplayMarkers.contains(where: { compact.contains($0) })
    }

    /// True when an iPhone uploaded image/sketch explicitly asks to display on the Mac floating canvas.
    public static func isDisplayOnMacIntent(_ question: String) -> Bool {
        let compact = question.lowercased().filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        if ExecutionPolicy.isCanvasSuppressedByUtterance(question) { return false }
        let triggers = ["投到mac", "投屏到mac", "投到电脑", "显示在mac", "显示在电脑", "放到mac屏幕", "上mac屏幕", "投到屏幕"]
        return triggers.contains(where: { compact.contains($0) })
    }

    /// Parses offline, zero-cost local Mac canvas commands:
    /// - Closing the floating canvas ("把 Mac 画板关了" / "关掉画板")
    /// - Displaying the last rich-media image on Mac ("把画好的图显示在 Mac 屏幕上")
    /// - Zero-latency local vector shapes & big-text Chinese reminder cards ("在 Mac 上画一个小星星" / "在屏幕上写大字提醒：下午三点开会")
    public static func parse(_ raw: String) -> Intent? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 240 else { return nil }
        if ExecutionPolicy.isCanvasSuppressedByUtterance(trimmed) {
            return nil
        }
        let compact = trimmed.filter { !$0.isWhitespace }
        let lower = compact.lowercased()

        // 1. Close canvas
        let closeCanvasWords = ["画板", "悬浮画板", "浮窗画板", "桌面画板"]
        let closeVerbs = ["关掉", "关闭", "关了", "收起", "隐藏", "清掉", "清除"]
        if closeCanvasWords.contains(where: { lower.contains($0) })
            && closeVerbs.contains(where: { lower.contains($0) }) {
            return .close
        }

        // 2. Show last generated/received image on Mac screen
        if wantsDisplayOnMac(trimmed) {
            let showLastPhrases = ["把画好的图", "把刚才的图", "把这张图", "把那张图", "把图片", "把涂鸦", "把刚才画的"]
            if showLastPhrases.contains(where: { lower.contains($0) }) {
                return .showLastOnMac
            }
        }

        // 3. Big-text Chinese card / reminder on Mac screen (0ms offline CoreGraphics!)
        let bigTextTriggers = [
            "写大字提醒：", "写大字提醒:", "写大字提醒", "写大字：", "写大字:", "写大字",
            "显示大字提醒：", "显示大字提醒:", "显示大字：", "显示大字:",
            "显示提醒：", "显示提醒:", "写一行大字：", "写一行大字:", "写上：", "写上:"
        ]
        if wantsDisplayOnMac(trimmed) || lower.contains("写大字") {
            for marker in bigTextTriggers {
                if let range = trimmed.range(of: marker) {
                    let content = String(trimmed[range.upperBound...])
                        .trimmingCharacters(in: CharacterSet(charactersIn: " ：:「」『』“”\"'"))
                    if !content.isEmpty {
                        let isReminder = marker.contains("提醒") || lower.contains("提醒")
                        let spec = CanvasSketch.Spec(
                            title: isReminder ? "家庭提醒" : nil,
                            body: content,
                            theme: isReminder ? .cream : .midnight,
                            shapes: []
                        )
                        return .drawLocal(spec, summary: "已把「\(String(content.prefix(24)))」显示在 Mac 悬浮画板上。")
                    }
                }
            }
        }

        // 4. Instant offline vector shapes on Mac canvas (< 50ms, 0 API cost!)
        let drawVerbs = ["画", "绘"]
        if wantsDisplayOnMac(trimmed) && drawVerbs.contains(where: { lower.contains($0) }) {
            // Only intercept crisp local vector shapes; let complex scenes ("赛博朋克猫") fall through to AI `generate_image`.
            if (lower.contains("星星") || lower.contains("五角星")) && compact.count <= 24 {
                let spec = CanvasSketch.Spec(
                    title: "一颗小星星",
                    body: nil,
                    theme: .midnight,
                    shapes: [
                        .init(kind: .star, x: 0.50, y: 0.53, radius: 0.24, color: "gold", fill: true),
                        .init(kind: .star, x: 0.23, y: 0.34, radius: 0.055, color: "cyan", fill: true),
                        .init(kind: .star, x: 0.78, y: 0.38, radius: 0.048, color: "gold", fill: true),
                        .init(kind: .star, x: 0.74, y: 0.74, radius: 0.04, color: "white", fill: true)
                    ]
                )
                return .drawLocal(spec, summary: "已经在 Mac 悬浮画板上画好一颗小星星，也同步发了一份到手机。")
            }
            if (lower.contains("爱心") || lower.contains("心形") || lower.contains("红心")) && compact.count <= 24 {
                let spec = CanvasSketch.Spec(
                    title: "一颗爱心",
                    body: nil,
                    theme: .cream,
                    shapes: [
                        .init(kind: .heart, x: 0.50, y: 0.54, radius: 0.23, color: "red", fill: true),
                        .init(kind: .heart, x: 0.24, y: 0.36, radius: 0.055, color: "pink", fill: true),
                        .init(kind: .heart, x: 0.77, y: 0.38, radius: 0.05, color: "coral", fill: true)
                    ]
                )
                return .drawLocal(spec, summary: "已经在 Mac 悬浮画板上画好一颗爱心，也同步发了一份到手机。")
            }
            if (lower.contains("笑脸")) && compact.count <= 24 {
                let spec = CanvasSketch.Spec(
                    title: "开心笑脸",
                    body: nil,
                    theme: .cream,
                    shapes: [
                        .init(kind: .circle, x: 0.50, y: 0.54, radius: 0.24, color: "gold", fill: true),
                        .init(kind: .circle, x: 0.42, y: 0.47, radius: 0.025, color: "ink", fill: true),
                        .init(kind: .circle, x: 0.58, y: 0.47, radius: 0.025, color: "ink", fill: true),
                        .init(kind: .polyline, points: [
                            .init(x: 0.40, y: 0.59),
                            .init(x: 0.45, y: 0.64),
                            .init(x: 0.50, y: 0.66),
                            .init(x: 0.55, y: 0.64),
                            .init(x: 0.60, y: 0.59)
                        ], color: "ink", fill: false, lineWidth: 7)
                    ]
                )
                return .drawLocal(spec, summary: "已经在 Mac 悬浮画板上画好一个笑脸，也同步发了一份到手机。")
            }
            if (lower.contains("圆圈") || lower.contains("圆形") || lower.contains("画个圆") || lower.contains("画一个圆")) && compact.count <= 22 {
                let spec = CanvasSketch.Spec(
                    title: "圆形",
                    body: nil,
                    theme: .midnight,
                    shapes: [
                        .init(kind: .circle, x: 0.50, y: 0.54, radius: 0.24, color: "cyan", fill: false, lineWidth: 10)
                    ]
                )
                return .drawLocal(spec, summary: "已经在 Mac 悬浮画板上画好一个圆，也同步发了一份到手机。")
            }
        }

        return nil
    }
}
