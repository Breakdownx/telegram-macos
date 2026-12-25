import Foundation

public struct SvgImage {
    public let width: Int, height: Int, bytesPerRow: Int
    public let pixels: [UInt8]

    public init?(width: Int, height: Int, bytesPerRow: Int, pixels: [UInt8]) {
        guard (1 ... 65536).contains(width), (1 ... 65536).contains(height), (width * 4 ... 1 << 24).contains(bytesPerRow), pixels.count >= bytesPerRow * height else { return nil }
        (self.width, self.height, self.bytesPerRow, self.pixels) = (width, height, bytesPerRow, pixels)
    }
}

public struct SvgColor {
    let red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat

    public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) { (self.red, self.green, self.blue, self.alpha) = (red, green, blue, alpha) }
}

final class SvgCanvas {
    private static let tolerance = 0.04, workOfAPoint = 16, pixelsPerWork = 16

    private let width: Int, height: Int
    private var pixels: [UInt8], area = SvgArea()
    private var coverage: SvgCoverage?
    private var layers: [SvgSheet] = [], spare: [SvgSheet] = [], room = 1 << 27
    private var place: SvgPlace
    private var fillInk = SIMD4<Float>(0, 0, 0, 1), strokeInk = SIMD4<Float>(0, 0, 0, 1)
    private var line = SvgOutline(width: 1, miterLimit: 10, cap: 0, join: 0)
    private var subpaths: [SvgSubpath] = []
    private(set) var mostWork: Int, work = 0
    private var aside: (mostWork: Int, work: Int), isAside = false
    var hasRoomAside: Bool { isAside ? work <= mostWork / 3 * 2 : aside.work <= aside.mostWork / 3 * 2 }

    init?(size: CGSize, scale: CGFloat, mostWork: Int = 1 << 24) {
        let width = (size.width * scale).rounded(.up), height = (size.height * scale).rounded(.up)
        guard width.isFinite, height.isFinite, width >= 1, height >= 1, width <= 16384, height <= 16384, width * height <= 16_777_216 else { return nil }
        (self.width, self.height, self.mostWork, aside) = (Int(width), Int(height), mostWork, (mostWork / 4 * 3, 0))
        pixels = [UInt8](repeating: 0, count: self.width * self.height * 4)
        coverage = SvgCoverage(width: self.width, height: self.height)
        place = SvgPlace(x: 0, y: Double(height), across: Double(scale), down: -Double(scale))
    }

    func translate(_ x: CGFloat, _ y: CGFloat) { place = SvgPlace(x: place.x + Double(x) * place.across, y: place.y + Double(y) * place.down, across: place.across, down: place.down) }
    func scale(_ x: CGFloat, _ y: CGFloat) { place = SvgPlace(x: place.x, y: place.y, across: place.across * Double(x), down: place.down * Double(y)) }

    func clear(_ rect: CGRect) {}

    func fill(_ rect: CGRect, _ color: SvgColor) {
        setInk(color, alpha: color.alpha, isStroke: false)
        beginPath()
        move(to: rect.origin)
        line(to: CGPoint(x: rect.maxX, y: rect.minY))
        line(to: CGPoint(x: rect.maxX, y: rect.maxY))
        line(to: CGPoint(x: rect.minX, y: rect.maxY))
        fillPath(isEvenOdd: false)
    }

    func setInk(white: CGFloat, alpha: CGFloat, isStroke: Bool) { setInk(SvgColor(red: white, green: white, blue: white, alpha: alpha), alpha: alpha, isStroke: isStroke) }

    func setInk(_ color: SvgColor?, alpha: CGFloat, isStroke: Bool) {
        let color = color ?? SvgColor(red: 0, green: 0, blue: 0, alpha: 1), alpha = Float(max(0, min(1, alpha)))
        let ink = SIMD4(Float(color.blue) * alpha, Float(color.green) * alpha, Float(color.red) * alpha, alpha)
        if isStroke { strokeInk = ink } else { fillInk = ink }
    }

    func setLine(width: CGFloat, miterLimit: CGFloat, cap: Int32, join: Int32) { line = SvgOutline(width: Double(width), miterLimit: Double(miterLimit), cap: cap, join: join) }

    func beginPath() { subpaths = [] }

    func move(to point: CGPoint) {
        guard allows(points: 1) else { return }
        subpaths.append(SvgSubpath(point.placed(place)))
    }

    func line(to point: CGPoint) {
        guard !subpaths.isEmpty else { return move(to: point) }
        guard allows(points: 1) else { return }
        subpaths[subpaths.count - 1].add(point.placed(place))
    }

    func closePath() { if !subpaths.isEmpty { subpaths[subpaths.count - 1].isClosed = true } }

    func curve(_ first: CGPoint, _ second: CGPoint, to end: CGPoint) {
        if subpaths.isEmpty { move(to: first) }
        guard let start = subpaths.last?.points.last else { return }
        let bend = SvgBend(start, first.placed(place), second.placed(place), end.placed(place), tolerance: Self.tolerance)
        guard allows(points: bend.parts) else { return }
        subpaths[subpaths.count - 1].add(bend)
    }

    func fillPath(isEvenOdd: Bool) {
        guard strokeOrFillVisible(fillInk), work <= mostWork else {
            subpaths.removeAll(keepingCapacity: true)
            return
        }
        var cov = takeCoverage()
        defer { coverage = cov }
        cov.begin(isEvenOdd: isEvenOdd)
        for subpath in subpaths { cov.addPolygon(subpath.points) }
        paintCoverage(&cov, .solid(fillInk), inside: nil)
        subpaths.removeAll(keepingCapacity: true)
    }

    func strokePath() {
        let outline = SvgOutline(width: line.width * abs(place.across), miterLimit: line.miterLimit, cap: line.cap, join: line.join)
        var cov = takeCoverage()
        defer { coverage = cov }
        cov.begin(isEvenOdd: false)
        for path in subpaths {
            let count = outline.emitEdges(path, tolerance: Self.tolerance, room: (mostWork - work) / Self.workOfAPoint, into: &cov)
            guard allows(points: count) else { return }
        }
        if strokeInk.w > 0, work <= mostWork {
            paintCoverage(&cov, .solid(strokeInk), inside: nil)
        }
        subpaths.removeAll(keepingCapacity: true)
    }

    private func strokeOrFillVisible(_ ink: SIMD4<Float>) -> Bool { ink.w > 0 }

    private func takeCoverage() -> SvgCoverage {
        if let existing = coverage {
            coverage = nil
            return existing
        }
        return SvgCoverage(width: width, height: height)
    }

    func image() -> SvgImage? { work > mostWork ? nil : SvgImage(width: width, height: height, bytesPerRow: width * 4, pixels: pixels) }

    func paint(_ polygons: [[SvgPoint]], isEvenOdd: Bool, _ shade: SvgShade, inside mask: SvgSheet? = nil) {
        guard shade.isVisible, work <= mostWork else { return }
        var cov = takeCoverage()
        defer { coverage = cov }
        cov.reset(polygons, isEvenOdd: isEvenOdd)
        paintCoverage(&cov, shade, inside: mask)
    }

    func paintSubpaths(_ subpaths: [SvgSubpath], matrix: AffineTransform, isEvenOdd: Bool, _ shade: SvgShade, inside mask: SvgSheet? = nil) {
        guard shade.isVisible, work <= mostWork else { return }
        var cov = takeCoverage()
        defer { coverage = cov }
        cov.begin(isEvenOdd: isEvenOdd)
        for subpath in subpaths { cov.addPolygon(subpath.points, matrix: matrix) }
        paintCoverage(&cov, shade, inside: mask)
    }

    func paintStrokes(_ subpaths: [SvgSubpath], _ outline: SvgOutline, tolerance: Double, matrix: AffineTransform, _ shade: SvgShade, inside mask: SvgSheet? = nil) {
        guard shade.isVisible, work <= mostWork else { return }
        var cov = takeCoverage()
        defer { coverage = cov }
        cov.begin(isEvenOdd: false)
        for path in subpaths {
            let count = outline.emitEdges(path, tolerance: tolerance, room: (mostWork - work) / Self.workOfAPoint, matrix: matrix, into: &cov)
            guard allows(points: count) else { return }
        }
        paintCoverage(&cov, shade, inside: mask)
    }

    private func paintCoverage(_ coverage: inout SvgCoverage, _ shade: SvgShade, inside mask: SvgSheet?) {
        guard allows(coverage.rows) else { return }
        let width = self.width
        var pixels = self.pixels
        self.pixels = []
        defer { self.pixels = pixels }
        if let ink = shade.ink {
            let isOpaque = ink.w >= 1
            let sb = isOpaque ? UInt8(max(0, min(255, (ink.x * 255).rounded()))) : 0
            let sg = isOpaque ? UInt8(max(0, min(255, (ink.y * 255).rounded()))) : 0
            let sr = isOpaque ? UInt8(max(0, min(255, (ink.z * 255).rounded()))) : 0
            let sa = isOpaque ? UInt8(max(0, min(255, (ink.w * 255).rounded()))) : 0
            if let veil = mask?.values {
                coverage.forEachRow { row, columns, full, values in
                    guard allows(1 + columns.count / Self.pixelsPerWork) else { return }
                    area.add(columns, row)
                    let rowBase = row * width
                    if columns.lowerBound < full.lowerBound {
                        for column in columns.lowerBound ..< full.lowerBound {
                            let raw = values[column]
                            guard raw > 0 else { continue }
                            let place = rowBase + column
                            let v = veil[place]
                            guard v > 0 else { continue }
                            let cover = min(1, raw) * (Float(v) / 255)
                            let index = place * 4
                            if isOpaque && cover >= 1 {
                                pixels[index] = sb
                                pixels[index + 1] = sg
                                pixels[index + 2] = sr
                                pixels[index + 3] = sa
                            } else if cover > 0 {
                                Self.blend(ink * cover, &pixels, at: index)
                            }
                        }
                    }
                    if !full.isEmpty {
                        if isOpaque {
                            for column in full {
                                let place = rowBase + column
                                let v = veil[place]
                                guard v > 0 else { continue }
                                let index = place * 4
                                if v == 255 {
                                    pixels[index] = sb
                                    pixels[index + 1] = sg
                                    pixels[index + 2] = sr
                                    pixels[index + 3] = sa
                                } else {
                                    Self.blend(ink * (Float(v) / 255), &pixels, at: index)
                                }
                            }
                        } else {
                            for column in full {
                                let place = rowBase + column
                                let v = veil[place]
                                guard v > 0 else { continue }
                                Self.blend(ink * (Float(v) / 255), &pixels, at: place * 4)
                            }
                        }
                    }
                    if full.upperBound < columns.upperBound {
                        for column in full.upperBound ..< columns.upperBound {
                            let raw = values[column]
                            guard raw > 0 else { continue }
                            let place = rowBase + column
                            let v = veil[place]
                            guard v > 0 else { continue }
                            let cover = min(1, raw) * (Float(v) / 255)
                            let index = place * 4
                            if isOpaque && cover >= 1 {
                                pixels[index] = sb
                                pixels[index + 1] = sg
                                pixels[index + 2] = sr
                                pixels[index + 3] = sa
                            } else if cover > 0 {
                                Self.blend(ink * cover, &pixels, at: index)
                            }
                        }
                    }
                }
            } else if isOpaque {
                coverage.forEachRow { row, columns, full, values in
                    guard allows(1 + columns.count / Self.pixelsPerWork) else { return }
                    area.add(columns, row)
                    let rowBase = row * width
                    if columns.lowerBound < full.lowerBound {
                        for column in columns.lowerBound ..< full.lowerBound {
                            let raw = values[column]
                            guard raw > 0 else { continue }
                            let index = (rowBase + column) * 4
                            if raw >= 1 {
                                pixels[index] = sb
                                pixels[index + 1] = sg
                                pixels[index + 2] = sr
                                pixels[index + 3] = sa
                            } else {
                                Self.blend(ink * raw, &pixels, at: index)
                            }
                        }
                    }
                    if !full.isEmpty {
                        var index = (rowBase + full.lowerBound) * 4
                        let end = (rowBase + full.upperBound) * 4
                        while index < end {
                            pixels[index] = sb
                            pixels[index + 1] = sg
                            pixels[index + 2] = sr
                            pixels[index + 3] = sa
                            index += 4
                        }
                    }
                    if full.upperBound < columns.upperBound {
                        for column in full.upperBound ..< columns.upperBound {
                            let raw = values[column]
                            guard raw > 0 else { continue }
                            let index = (rowBase + column) * 4
                            if raw >= 1 {
                                pixels[index] = sb
                                pixels[index + 1] = sg
                                pixels[index + 2] = sr
                                pixels[index + 3] = sa
                            } else {
                                Self.blend(ink * raw, &pixels, at: index)
                            }
                        }
                    }
                }
            } else {
                let ink255 = ink * 255, rest = 1 - ink.w
                coverage.forEachRow { row, columns, full, values in
                    guard allows(1 + columns.count / Self.pixelsPerWork) else { return }
                    area.add(columns, row)
                    let rowBase = row * width
                    if columns.lowerBound < full.lowerBound {
                        for column in columns.lowerBound ..< full.lowerBound {
                            let raw = values[column]
                            guard raw > 0 else { continue }
                            Self.blend(ink * min(1, raw), &pixels, at: (rowBase + column) * 4)
                        }
                    }
                    if !full.isEmpty {
                        var index = (rowBase + full.lowerBound) * 4
                        let end = (rowBase + full.upperBound) * 4
                        while index < end {
                            pixels[index] = UInt8(max(0, min(255, (ink255.x + Float(pixels[index]) * rest).rounded())))
                            pixels[index + 1] = UInt8(max(0, min(255, (ink255.y + Float(pixels[index + 1]) * rest).rounded())))
                            pixels[index + 2] = UInt8(max(0, min(255, (ink255.z + Float(pixels[index + 2]) * rest).rounded())))
                            pixels[index + 3] = UInt8(max(0, min(255, (ink255.w + Float(pixels[index + 3]) * rest).rounded())))
                            index += 4
                        }
                    }
                    if full.upperBound < columns.upperBound {
                        for column in full.upperBound ..< columns.upperBound {
                            let raw = values[column]
                            guard raw > 0 else { continue }
                            Self.blend(ink * min(1, raw), &pixels, at: (rowBase + column) * 4)
                        }
                    }
                }
            }
        } else if let ramp = shade.ramp {
            let veil = mask?.values
            coverage.forEachRow { row, columns, full, values in
                guard allows(1 + columns.count * 4 / Self.pixelsPerWork) else { return }
                area.add(columns, row)
                ramp.paintRow(row, columns: columns, full: full, values: values, veil: veil, pixels: &pixels, rowBase: row * width)
            }
        }
    }

    func begin() {
        guard let sheet = sheet(4) else { return }
        exchange(sheet)
        layers.append(sheet)
    }

    func end(opacity: Float, inside mask: SvgSheet?) {
        guard work <= mostWork, let sheet = layers.popLast() else { return }
        exchange(sheet)
        defer { release(sheet) }
        guard allows(1 + sheet.area.count * 2 / Self.pixelsPerWork) else { return }
        let width = self.width, source = sheet.values, left = sheet.area.left, right = sheet.area.right
        var pixels = self.pixels
        self.pixels = []
        defer { self.pixels = pixels }
        if let veil = mask?.values {
            for row in sheet.area.rows {
                area.add(sheet.area.columns, row)
                let rowBase = row * width
                for place in rowBase + left ..< rowBase + right {
                    let index = place * 4
                    let sa = source[index + 3]
                    guard sa > 0 else { continue }
                    let v = veil[place]
                    guard v > 0 else { continue }
                    if opacity >= 1 && v == 255 && sa == 255 {
                        pixels[index] = source[index]
                        pixels[index + 1] = source[index + 1]
                        pixels[index + 2] = source[index + 2]
                        pixels[index + 3] = 255
                        continue
                    }
                    let cover = opacity * (Float(v) / 255)
                    if cover > 0 {
                        let color = (SIMD4(Float(source[index]), Float(source[index + 1]), Float(source[index + 2]), Float(sa)) / 255) * cover
                        if (pixels[index] | pixels[index + 1] | pixels[index + 2] | pixels[index + 3]) == 0 {
                            pixels[index] = UInt8(max(0, min(255, (color.x * 255).rounded())))
                            pixels[index + 1] = UInt8(max(0, min(255, (color.y * 255).rounded())))
                            pixels[index + 2] = UInt8(max(0, min(255, (color.z * 255).rounded())))
                            pixels[index + 3] = UInt8(max(0, min(255, (color.w * 255).rounded())))
                        } else {
                            Self.blend(color, &pixels, at: index)
                        }
                    }
                }
            }
        } else if opacity > 0 {
            for row in sheet.area.rows {
                area.add(sheet.area.columns, row)
                let rowBase = row * width
                for place in rowBase + left ..< rowBase + right {
                    let index = place * 4
                    let sa = source[index + 3]
                    guard sa > 0 else { continue }
                    if opacity >= 1 && sa == 255 {
                        pixels[index] = source[index]
                        pixels[index + 1] = source[index + 1]
                        pixels[index + 2] = source[index + 2]
                        pixels[index + 3] = 255
                        continue
                    }
                    let color = (SIMD4(Float(source[index]), Float(source[index + 1]), Float(source[index + 2]), Float(sa)) / 255) * opacity
                    if (pixels[index] | pixels[index + 1] | pixels[index + 2] | pixels[index + 3]) == 0 {
                        pixels[index] = UInt8(max(0, min(255, (color.x * 255).rounded())))
                        pixels[index + 1] = UInt8(max(0, min(255, (color.y * 255).rounded())))
                        pixels[index + 2] = UInt8(max(0, min(255, (color.z * 255).rounded())))
                        pixels[index + 3] = UInt8(max(0, min(255, (color.w * 255).rounded())))
                    } else {
                        Self.blend(color, &pixels, at: index)
                    }
                }
            }
        }
    }

    func endAsMask(isAlpha: Bool, inside mask: SvgSheet?) -> SvgSheet? {
        guard work <= mostWork, let sheet = layers.popLast() else { return nil }
        exchange(sheet)
        defer { release(sheet) }
        guard allows(1 + sheet.area.count * 2 / Self.pixelsPerWork), let result = self.sheet(1) else { return nil }
        result.area = sheet.area
        let width = self.width, source = sheet.values, left = sheet.area.left, right = sheet.area.right
        var output = result.values
        result.values = []
        defer { result.values = output }
        if isAlpha {
            if let veil = mask?.values {
                for row in sheet.area.rows {
                    let rowBase = row * width
                    for place in rowBase + left ..< rowBase + right {
                        let alpha = source[place * 4 + 3]
                        guard alpha > 0 else { continue }
                        output[place] = UInt8(max(0, min(255, ((Float(alpha) / 255) * Float(veil[place])).rounded())))
                    }
                }
            } else {
                for row in sheet.area.rows {
                    let rowBase = row * width
                    for place in rowBase + left ..< rowBase + right {
                        let alpha = source[place * 4 + 3]
                        if alpha > 0 { output[place] = alpha }
                    }
                }
            }
        } else if let veil = mask?.values {
            for row in sheet.area.rows {
                let rowBase = row * width
                for place in rowBase + left ..< rowBase + right {
                    let index = place * 4
                    guard source[index + 3] > 0 else { continue }
                    let v = veil[place]
                    guard v > 0 else { continue }
                    let b = source[index], g = source[index + 1], r = source[index + 2]
                    if b == 255 && g == 255 && r == 255 {
                        output[place] = v
                    } else {
                        let light = (Float(r) / 255) * 0.2125 + (Float(g) / 255) * 0.7154 + (Float(b) / 255) * 0.0721
                        output[place] = UInt8(max(0, min(255, (light * Float(v)).rounded())))
                    }
                }
            }
        } else {
            for row in sheet.area.rows {
                let rowBase = row * width
                for place in rowBase + left ..< rowBase + right {
                    let index = place * 4
                    guard source[index + 3] > 0 else { continue }
                    let b = source[index], g = source[index + 1], r = source[index + 2]
                    if b == 255 && g == 255 && r == 255 {
                        output[place] = 255
                    } else {
                        let light = (Float(r) / 255) * 0.2125 + (Float(g) / 255) * 0.7154 + (Float(b) / 255) * 0.0721
                        output[place] = UInt8(max(0, min(255, (light * 255).rounded())))
                    }
                }
            }
        }
        return result
    }

    func release(_ sheet: SvgSheet) {
        let width = self.width, depth = sheet.depth, left = sheet.area.left, right = sheet.area.right
        if left < right {
            var values = sheet.values
            sheet.values = []
            if left == 0 && right == width {
                let start = sheet.area.top * width * depth, end = sheet.area.bottom * width * depth
                if start < end { values.replaceSubrange(start ..< end, with: repeatElement(0, count: end - start)) }
            } else {
                let span = (right - left) * depth
                for row in sheet.area.rows {
                    let start = (row * width + left) * depth
                    values.replaceSubrange(start ..< start + span, with: repeatElement(0, count: span))
                }
            }
            sheet.values = values
        }
        sheet.area = SvgArea()
        spare.append(sheet)
    }

    func refuse() { work = mostWork + 1 }

    @discardableResult
    func aside<Result>(_ draw: () -> Result?) -> Result? {
        guard !isAside else { return draw() }
        guard work <= mostWork, aside.work <= aside.mostWork else { return nil }
        let depth = layers.count
        func turn() { (mostWork, work, aside, isAside) = (aside.mostWork, aside.work, (mostWork, work), !isAside) }
        turn()
        let result = draw()
        while layers.count > depth, let sheet = layers.popLast() {
            exchange(sheet)
            release(sheet)
        }
        turn()
        return result
    }

    func isNear(_ corners: [SvgPoint]) -> Bool {
        corners.contains { $0.x >= 0 } && corners.contains { $0.y >= 0 } && corners.contains { $0.x <= Double(width) } && corners.contains { $0.y <= Double(height) }
    }

    private func exchange(_ sheet: SvgSheet) {
        swap(&pixels, &sheet.values)
        swap(&area, &sheet.area)
    }

    private func sheet(_ depth: Int) -> SvgSheet? {
        guard allows(Self.pixelsPerWork) else { return nil }
        if let index = spare.lastIndex(where: { $0.depth == depth }) { return spare.remove(at: index) }
        let count = width * height * depth
        if count > room {
            room += spare.reduce(0) { $0 + $1.values.count }
            spare = []
        }
        guard count <= room, allows(count / 1024) else {
            refuse()
            return nil
        }
        room -= count
        return SvgSheet(count, depth: depth)
    }

    func allows(_ more: Int) -> Bool {
        if work <= mostWork { work += more }
        return work <= mostWork
    }

    func allows(points: Int) -> Bool { allows(points * Self.workOfAPoint) }

    @inline(__always)
    private static func blend(_ ink: SIMD4<Float>, _ pixels: inout [UInt8], at index: Int) {
        let rest = 1 - ink.w
        pixels[index] = UInt8(max(0, min(255, (ink.x * 255 + Float(pixels[index]) * rest).rounded())))
        pixels[index + 1] = UInt8(max(0, min(255, (ink.y * 255 + Float(pixels[index + 1]) * rest).rounded())))
        pixels[index + 2] = UInt8(max(0, min(255, (ink.z * 255 + Float(pixels[index + 2]) * rest).rounded())))
        pixels[index + 3] = UInt8(max(0, min(255, (ink.w * 255 + Float(pixels[index + 3]) * rest).rounded())))
    }

    func stamp(_ image: SvgImage, in slot: CGRect, angle: CGFloat, isPattern: Bool) {
        let fit = min(slot.size.width / CGFloat(image.width), slot.size.height / CGFloat(image.height)), size = (x: Double(CGFloat(image.width) * fit), y: Double(CGFloat(image.height) * fit))
        guard size.x > 0, size.y > 0, size.x.isFinite, size.y.isFinite else { return }
        let start = slot.origin.placed(place), end = CGPoint(x: slot.maxX, y: slot.maxY).placed(place)
        let left = min(start.x, end.x), right = max(start.x, end.x), top = min(start.y, end.y), bottom = max(start.y, end.y)
        guard left < Double(width), right > 0, top < Double(height), bottom > 0 else { return }
        let sampler = SvgSampler(image, step: 1 / (abs(place.across) * Double(fit))), middle = (x: Double(slot.midX), y: Double(slot.midY)), sine = sin(Double(angle)), cosine = cos(Double(angle))
        let rows = Int(max(0, top)) ..< Int(min(Double(height), bottom).rounded(.up)), columns = Int(max(0, left)) ..< Int(min(Double(width), right).rounded(.up))
        guard allows(1 + rows.count * columns.count * sampler.samples * sampler.samples / Self.pixelsPerWork) else { return }
        let width = self.width, place = self.place
        let invAcross = 1 / place.across, invDown = 1 / place.down, invSizeX = 1 / size.x, invSizeY = 1 / size.y
        var pixels = self.pixels
        self.pixels = []
        defer { self.pixels = pixels }
        if isPattern {
            for row in rows {
                let high = min(bottom, Double(row + 1)) - max(top, Double(row))
                let y = (Double(row) + 0.5 - place.y) * invDown - middle.y
                let sinY = sine * y, cosY = cosine * y
                let rowBase = row * width
                for column in columns {
                    let cover = high * (min(right, Double(column + 1)) - max(left, Double(column)))
                    let x = (Double(column) + 0.5 - place.x) * invAcross - middle.x
                    let u = (cosine * x + sinY) * invSizeX + 0.5, v = (cosY - sine * x) * invSizeY + 0.5
                    let alpha = sampler.alpha(u, v) * Float(cover)
                    if alpha > 0 { Self.blend(SIMD4(0, 0, 0, alpha), &pixels, at: (rowBase + column) * 4) }
                }
            }
        } else {
            for row in rows {
                let high = min(bottom, Double(row + 1)) - max(top, Double(row))
                let y = (Double(row) + 0.5 - place.y) * invDown - middle.y
                let sinY = sine * y, cosY = cosine * y
                let rowBase = row * width
                for column in columns {
                    let cover = high * (min(right, Double(column + 1)) - max(left, Double(column)))
                    let x = (Double(column) + 0.5 - place.x) * invAcross - middle.x
                    let u = (cosine * x + sinY) * invSizeX + 0.5, v = (cosY - sine * x) * invSizeY + 0.5
                    let color = sampler.color(u, v) * Float(cover)
                    if color.w > 0 { Self.blend(color, &pixels, at: (rowBase + column) * 4) }
                }
            }
        }
    }
}

struct SvgArea {
    private(set) var left = Int.max, right = 0, top = Int.max, bottom = 0
    var rows: Range<Int> { min(top, bottom) ..< bottom }
    var columns: Range<Int> { min(left, right) ..< right }
    var count: Int { rows.count * columns.count }

    mutating func add(_ columns: Range<Int>, _ row: Int) {
        (left, right) = (min(left, columns.lowerBound), max(right, columns.upperBound))
        (top, bottom) = (min(top, row), max(bottom, row + 1))
    }
}

final class SvgSheet {
    let depth: Int
    fileprivate(set) var values: [UInt8], area = SvgArea()

    init(_ count: Int, depth: Int) { (self.depth, values) = (depth, [UInt8](repeating: 0, count: count)) }
}

struct SvgPlace {
    let x: Double, y: Double, across: Double, down: Double
}

typealias SvgPoint = SIMD2<Double>

private extension CGPoint {
    func placed(_ place: SvgPlace) -> SvgPoint { SvgPoint(place.x + Double(x) * place.across, place.y + Double(y) * place.down) }
}

struct SvgSubpath {
    private(set) var points: [SvgPoint]
    private(set) var isInsideCurve = [false]
    var isClosed = false

    init(_ start: SvgPoint) { points = [start] }

    mutating func add(_ point: SvgPoint, isInsideCurve: Bool = false) {
        points.append(point)
        self.isInsideCurve.append(isInsideCurve)
    }

    mutating func add(_ bend: SvgBend) {
        points.reserveCapacity(points.count + bend.parts)
        isInsideCurve.reserveCapacity(isInsideCurve.count + bend.parts)
        let denom = Double(bend.parts)
        for part in 1 ..< bend.parts {
            let t = Double(part) / denom, u = 1 - t
            add(bend.start * (u * u * u) + bend.first * (3 * u * u * t) + bend.second * (3 * u * t * t) + bend.end * (t * t * t), isInsideCurve: true)
        }
        add(bend.end)
    }
}

struct SvgBend {
    let start: SvgPoint, first: SvgPoint, second: SvgPoint, end: SvgPoint
    let parts: Int

    init(_ start: SvgPoint, _ first: SvgPoint, _ second: SvgPoint, _ end: SvgPoint, tolerance: Double) {
        (self.start, self.first, self.second, self.end) = (start, first, second, end)
        let depth = max(length(start - 2 * first + second), length(first - 2 * second + end))
        parts = depth.isFinite ? Int(max(1, min(400, (0.75 * depth / tolerance).squareRoot().rounded(.up)))) : 1
    }
}

private func length(_ v: SvgPoint) -> Double { (v.x * v.x + v.y * v.y).squareRoot() }

struct SvgOutline {
    let width: Double, miterLimit: Double
    let cap: Int32, join: Int32

    func emitEdges(_ path: SvgSubpath, tolerance: Double, room: Int, matrix: AffineTransform? = nil, into coverage: inout SvgCoverage) -> Int {
        let half = width / 2
        guard half > 0, half.isFinite, path.points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return 0 }
        var points: [SvgPoint] = [], isSmooth: [Bool] = [], used = 0
        points.reserveCapacity(path.points.count)
        isSmooth.reserveCapacity(path.points.count)
        for (index, point) in path.points.enumerated() where points.last.map({ length(point - $0) > 1e-9 }) ?? true {
            points.append(point)
            isSmooth.append(path.isInsideCurve[index])
        }
        if path.isClosed, points.count > 1, length(points[0] - points[points.count - 1]) <= 1e-9 { points.removeLast() }
        let steps = Int(max(8, min(256, (Double.pi / acos(max(0, 1 - tolerance / half))).rounded(.up)))), count = path.isClosed ? points.count : points.count - 1
        let cosStep = cos(2 * Double.pi / Double(steps))
        let m = matrix
        @inline(__always) func move(_ p: SvgPoint) -> SvgPoint { m.map { $0.moved(p) } ?? p }
        func emitOriented(_ piece: [SvgPoint]) {
            let oriented = Self.area(piece) < 0 ? Array(piece.reversed()) : piece
            if let m { coverage.addPolygon(oriented, matrix: m) } else { coverage.addPolygon(oriented) }
            used += piece.count
        }
        func emitFullCap(_ center: SvgPoint) {
            let stepAngle = 2 * Double.pi / Double(steps)
            var prev = move(center + SvgPoint(half, 0))
            let firstPt = prev
            for step in 1 ..< steps {
                let angle = stepAngle * Double(step)
                let cur = move(center + SvgPoint(half * cos(angle), half * sin(angle)))
                coverage.addEdge(prev, cur)
                prev = cur
            }
            coverage.addEdge(prev, firstPt)
            used += steps + 1
        }
        func way(_ index: Int) -> SvgPoint {
            let next = index + 1 < points.count ? index + 1 : 0
            let step = points[next] - points[index]
            return step / length(step)
        }
        guard points.count > 1 else {
            if cap == 1 {
                if m == nil { emitFullCap(points[0]) } else { emitOriented(arc(points[0], SvgPoint(half, 0), 2 * Double.pi, steps)) }
            }
            if cap == 2 {
                let p = points[0]
                coverage.addQuad(move(p + SvgPoint(-half, -half)), move(p + SvgPoint(half, -half)), move(p + SvgPoint(half, half)), move(p + SvgPoint(-half, half)))
                used += 4
            }
            return used
        }
        var before = path.isClosed ? way(count - 1) : .zero
        for index in 0 ..< count where used <= room {
            let after = way(index), side = SvgPoint(-after.y, after.x) * half
            var from = points[index], to = points[index + 1 < points.count ? index + 1 : 0]
            if path.isClosed || index > 0 {
                let cross = before.x * after.y - before.y * after.x, along = before.x * after.x + before.y * after.y
                if !(abs(cross) < 1e-12 && along > 0) {
                    let cSide = cross > 0 ? -half : half
                    let first = SvgPoint(-before.y, before.x) * cSide, second = SvgPoint(-after.y, after.x) * cSide
                    if isSmooth[index] || join == 1 {
                        if along >= cosStep {
                            let pf = move(from), p1 = move(from + first), p2 = move(from + second)
                            if cross > 0 {
                                coverage.addTriangle(pf, p1, p2)
                            } else {
                                coverage.addTriangle(pf, p2, p1)
                            }
                            used += 3
                        } else {
                            let turn = (cross > 0 ? 1 : -1) * acos(max(-1, min(1, along)))
                            emitOriented(arc(from, first, turn, steps, prefix: from))
                        }
                    } else if join == 0, along > -1 + 1e-12, (2 / (1 + along)).squareRoot() <= miterLimit {
                        let middle = first + second
                        let tip = from + middle * (2 * half * half / (middle.x * middle.x + middle.y * middle.y))
                        let pf = move(from), p1 = move(from + first), pt = move(tip), p2 = move(from + second)
                        if cross > 0 {
                            coverage.addQuad(pf, p1, pt, p2)
                        } else {
                            coverage.addQuad(pf, p2, pt, p1)
                        }
                        used += 4
                    } else {
                        let pf = move(from), p1 = move(from + first), p2 = move(from + second)
                        if cross > 0 {
                            coverage.addTriangle(pf, p1, p2)
                        } else {
                            coverage.addTriangle(pf, p2, p1)
                        }
                        used += 3
                    }
                }
            }
            if !path.isClosed, cap == 2 {
                if index == 0 { from -= after * half }
                if index == count - 1 { to += after * half }
            }
            coverage.addQuad(move(from - side), move(to - side), move(to + side), move(from + side))
            used += 4
            before = after
        }
        if !path.isClosed, cap == 1 {
            if m == nil {
                let c0 = points[0], c1 = points[count]
                let stepAngle = 2 * Double.pi / Double(steps)
                let startOff = SvgPoint(half, 0)
                var prev0 = c0 + startOff, prev1 = c1 + startOff
                let first0 = prev0, first1 = prev1
                for step in 1 ..< steps {
                    let angle = stepAngle * Double(step)
                    let off = SvgPoint(half * cos(angle), half * sin(angle))
                    let cur0 = c0 + off, cur1 = c1 + off
                    coverage.addEdge(prev0, cur0)
                    coverage.addEdge(prev1, cur1)
                    prev0 = cur0
                    prev1 = cur1
                }
                coverage.addEdge(prev0, first0)
                coverage.addEdge(prev1, first1)
                used += (steps + 1) * 2
            } else {
                emitOriented(arc(points[0], SvgPoint(half, 0), 2 * Double.pi, steps))
                emitOriented(arc(points[count], SvgPoint(half, 0), 2 * Double.pi, steps))
            }
        }
        return used
    }

    private static func area(_ polygon: [SvgPoint]) -> Double {
        polygon.indices.reduce(0) { sum, index in
            let next = polygon[(index + 1) % polygon.count]
            return sum + polygon[index].x * next.y - next.x * polygon[index].y
        }
    }

    private func arc(_ center: SvgPoint, _ start: SvgPoint, _ turn: Double, _ steps: Int, prefix: SvgPoint? = nil) -> [SvgPoint] {
        let count = max(1, Int((abs(turn) * Double(steps) / (2 * Double.pi)).rounded(.up)))
        var result: [SvgPoint] = []
        result.reserveCapacity(count + (prefix == nil ? 1 : 2))
        if let prefix { result.append(prefix) }
        result.append(center + start)
        let denom = Double(count)
        for step in 1 ... count {
            let angle = turn * Double(step) / denom, sine = sin(angle), cosine = cos(angle)
            result.append(center + SvgPoint(start.x * cosine - start.y * sine, start.x * sine + start.y * cosine))
        }
        return result
    }
}

struct SvgCoverage {
    private struct Edge {
        let top: Double, bottom: Double, x: Double, slope: Double
        let winding: Int

        @inline(__always)
        func crossing(_ y: Double) -> Double { x + (y - top) * slope }
    }

    private static let lines = 16
    private static let subY: [Double] = (0 ..< lines).map { (Double($0) + 0.5) / Double(lines) }

    private let width: Int, height: Int
    private var isEvenOdd = false
    private var edges: [Edge] = []
    private var edgeNext: [Int] = []
    private var bucketHead: [Int]
    private var minRow = Int.max, maxRow = -1
    private var active: [Edge] = []
    private var rowEdges: [Edge] = []
    private var crossings: [(x: Double, winding: Int)] = []
    private var lineCounts = [Int](repeating: 0, count: lines)
    private var lineData: [(x: Double, winding: Int)] = []
    private var pairs: [(Int, Int)] = []
    private var parts: [Float]
    private var spans: [Float]
    private(set) var rows = 0

    init(width: Int, height: Int) {
        (self.width, self.height) = (width, height)
        bucketHead = [Int](repeating: -1, count: height)
        parts = [Float](repeating: 0, count: width + 2)
        spans = [Float](repeating: 0, count: width + 2)
    }

    init(_ polygons: [[SvgPoint]], width: Int, height: Int, isEvenOdd: Bool) {
        self.init(width: width, height: height)
        reset(polygons, isEvenOdd: isEvenOdd)
    }

    mutating func begin(isEvenOdd: Bool) {
        self.isEvenOdd = isEvenOdd
        if minRow <= maxRow {
            for r in minRow ... maxRow { bucketHead[r] = -1 }
        }
        minRow = Int.max
        maxRow = -1
        edges.removeAll(keepingCapacity: true)
        edgeNext.removeAll(keepingCapacity: true)
        rows = 0
    }

    @inline(__always)
    private mutating func addSegment(_ from: SvgPoint, _ to: SvgPoint, heightD: Double) {
        guard from.y != to.y else { return }
        let (high, low, winding) = from.y < to.y ? (from, to, 1) : (to, from, -1)
        guard low.y > 0, high.y < heightD else { return }
        let row = high.y <= 0 ? 0 : min(height - 1, Int(high.y))
        let idx = edges.count
        edges.append(Edge(top: high.y, bottom: low.y, x: high.x, slope: (low.x - high.x) / (low.y - high.y), winding: winding))
        edgeNext.append(bucketHead[row])
        bucketHead[row] = idx
        if row < minRow { minRow = row }
        if row > maxRow { maxRow = row }
        rows += Int(min(heightD, low.y) - max(0, high.y)) + 1
    }

    @inline(__always)
    mutating func addEdge(_ from: SvgPoint, _ to: SvgPoint) {
        guard from.x.isFinite && from.y.isFinite && to.x.isFinite && to.y.isFinite else { return }
        addSegment(from, to, heightD: Double(height))
    }

    @inline(__always)
    mutating func addTriangle(_ a: SvgPoint, _ b: SvgPoint, _ c: SvgPoint) {
        guard a.x.isFinite && a.y.isFinite && b.x.isFinite && b.y.isFinite && c.x.isFinite && c.y.isFinite else { return }
        let heightD = Double(height)
        addSegment(c, a, heightD: heightD)
        addSegment(a, b, heightD: heightD)
        addSegment(b, c, heightD: heightD)
    }

    @inline(__always)
    mutating func addQuad(_ a: SvgPoint, _ b: SvgPoint, _ c: SvgPoint, _ d: SvgPoint) {
        guard a.x.isFinite && a.y.isFinite && b.x.isFinite && b.y.isFinite && c.x.isFinite && c.y.isFinite && d.x.isFinite && d.y.isFinite else { return }
        let heightD = Double(height)
        addSegment(d, a, heightD: heightD)
        addSegment(a, b, heightD: heightD)
        addSegment(b, c, heightD: heightD)
        addSegment(c, d, heightD: heightD)
    }

    mutating func addPolygon(_ polygon: [SvgPoint]) {
        let count = polygon.count
        guard count > 0, polygon.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return }
        let heightD = Double(height)
        var from = polygon[count - 1]
        for to in polygon {
            addSegment(from, to, heightD: heightD)
            from = to
        }
    }

    mutating func addPolygon(_ polygon: [SvgPoint], matrix: AffineTransform) {
        let count = polygon.count
        guard count > 0 else { return }
        let m11 = Double(matrix.m11), m12 = Double(matrix.m12), m21 = Double(matrix.m21), m22 = Double(matrix.m22), tX = Double(matrix.tX), tY = Double(matrix.tY)
        guard m11.isFinite && m12.isFinite && m21.isFinite && m22.isFinite && tX.isFinite && tY.isFinite else { return }
        let last = polygon[count - 1]
        var from = SvgPoint(m11 * last.x + m21 * last.y + tX, m12 * last.x + m22 * last.y + tY)
        guard from.x.isFinite && from.y.isFinite else { return }
        let startEdges = edges.count, startRows = rows, heightD = Double(height)
        for point in polygon {
            let to = SvgPoint(m11 * point.x + m21 * point.y + tX, m12 * point.x + m22 * point.y + tY)
            guard to.x.isFinite && to.y.isFinite else {
                while edges.count > startEdges {
                    let removed = edges.removeLast()
                    let prevNext = edgeNext.removeLast()
                    let r = removed.top <= 0 ? 0 : min(height - 1, Int(removed.top))
                    bucketHead[r] = prevNext
                }
                rows = startRows
                return
            }
            addSegment(from, to, heightD: heightD)
            from = to
        }
    }

    mutating func reset(_ polygons: [[SvgPoint]], isEvenOdd: Bool) {
        begin(isEvenOdd: isEvenOdd)
        for polygon in polygons { addPolygon(polygon) }
    }

    @inline(__always)
    private static func accumulateUnit(
        from rawFrom: Double,
        to rawTo: Double,
        width: Int,
        widthD: Double,
        left: inout Int,
        right: inout Int,
        parts: inout [Float],
        spans: inout [Float]
    ) {
        let from = max(0, min(widthD, rawFrom)), to = max(0, min(widthD, rawTo))
        guard to > from else { return }
        let start = Int(from), end = Int(to)
        if start < left { left = start }
        let r = min(width, end + 1)
        if r > right { right = r }
        if start == end {
            parts[start] += Float(to - from)
        } else {
            parts[start] += Float(Double(start + 1) - from)
            parts[end] += Float(to - Double(end))
            spans[start + 1] += 1
            spans[end] -= 1
        }
    }

    @inline(never)
    private static func rasterizeComplexRow(
        rowD: Double,
        yFirst: Double,
        yLast: Double,
        width: Int,
        widthD: Double,
        isEvenOdd: Bool,
        active: [Edge],
        activeCount: Int,
        rowEdges: inout [Edge],
        crossings: inout [(x: Double, winding: Int)],
        lineCounts: inout [Int],
        lineData: inout [(x: Double, winding: Int)],
        parts: inout [Float],
        spans: inout [Float]
    ) -> Range<Int> {
        let subY = Self.subY
        rowEdges.removeAll(keepingCapacity: true)
        for i in 0 ..< activeCount {
            let edge = active[i]
            if edge.top <= yLast && edge.bottom > yFirst { rowEdges.append(edge) }
        }
        let rCount = rowEdges.count
        guard rCount >= 2 else { return width ..< width }
        var left = width, right = 0
        if rCount <= 8 {
            let middle = rowD + 0.5
            for i in 1 ..< rCount {
                let edge = rowEdges[i], key = edge.crossing(middle)
                var j = i
                while j > 0 && rowEdges[j - 1].crossing(middle) > key {
                    rowEdges[j] = rowEdges[j - 1]
                    j -= 1
                }
                if j != i { rowEdges[j] = edge }
            }
            if crossings.count < rCount {
                crossings = [(x: Double, winding: Int)](repeating: (0, 0), count: rCount)
            }
            for line in 0 ..< Self.lines {
                let y = rowD + subY[line]
                var cCount = 0
                var prevX = -Double.infinity
                var isSorted = true
                for i in 0 ..< rCount {
                    let edge = rowEdges[i]
                    guard edge.top <= y && y < edge.bottom else { continue }
                    let x = edge.crossing(y)
                    if x < prevX { isSorted = false }
                    prevX = x
                    crossings[cCount] = (x: x, winding: edge.winding)
                    cCount += 1
                }
                if cCount < 2 { continue }
                if cCount == 2 {
                    let x0 = crossings[0].x, x1 = crossings[1].x
                    accumulateUnit(from: x0 < x1 ? x0 : x1, to: x0 < x1 ? x1 : x0, width: width, widthD: widthD, left: &left, right: &right, parts: &parts, spans: &spans)
                    continue
                }
                if !isSorted {
                    for i in 1 ..< cCount {
                        let item = crossings[i]
                        var j = i
                        while j > 0 && crossings[j - 1].x > item.x {
                            crossings[j] = crossings[j - 1]
                            j -= 1
                        }
                        if j != i { crossings[j] = item }
                    }
                }
                if isEvenOdd {
                    var idx = 0
                    while idx + 1 < cCount {
                        accumulateUnit(from: crossings[idx].x, to: crossings[idx + 1].x, width: width, widthD: widthD, left: &left, right: &right, parts: &parts, spans: &spans)
                        idx += 2
                    }
                } else {
                    var winding = 0
                    for idx in 0 ..< cCount - 1 {
                        winding += crossings[idx].winding
                        guard winding != 0 else { continue }
                        accumulateUnit(from: crossings[idx].x, to: crossings[idx + 1].x, width: width, widthD: widthD, left: &left, right: &right, parts: &parts, spans: &spans)
                    }
                }
            }
        } else {
            let stride = rCount
            let needed = Self.lines * stride
            if lineData.count < needed {
                lineData = [(x: Double, winding: Int)](repeating: (0, 0), count: max(needed, lineData.count * 2))
            }
            for l in 0 ..< Self.lines { lineCounts[l] = 0 }
            for i in 0 ..< rCount {
                let edge = rowEdges[i]
                var l0 = 0
                if edge.top > yFirst {
                    l0 = Int(((edge.top - rowD) * 16.0 - 0.5).rounded(.up))
                    if l0 < 0 { l0 = 0 }
                    if l0 > Self.lines { l0 = Self.lines }
                    while l0 < Self.lines && edge.top > rowD + subY[l0] { l0 += 1 }
                    while l0 > 0 && edge.top <= rowD + subY[l0 - 1] { l0 -= 1 }
                }
                var l1 = Self.lines
                if yLast >= edge.bottom {
                    l1 = Int(((edge.bottom - rowD) * 16.0 - 0.5).rounded(.up))
                    if l1 < 0 { l1 = 0 }
                    if l1 > Self.lines { l1 = Self.lines }
                    while l1 > 0 && rowD + subY[l1 - 1] >= edge.bottom { l1 -= 1 }
                    while l1 < Self.lines && rowD + subY[l1] < edge.bottom { l1 += 1 }
                }
                guard l0 < l1 else { continue }
                let ex = edge.x, etop = edge.top, eslope = edge.slope, ew = edge.winding
                if eslope == 0 {
                    for line in l0 ..< l1 {
                        let c = lineCounts[line]
                        lineData[line * stride + c] = (x: ex, winding: ew)
                        lineCounts[line] = c + 1
                    }
                } else {
                    for line in l0 ..< l1 {
                        let c = lineCounts[line]
                        let x = ex + (rowD + subY[line] - etop) * eslope
                        lineData[line * stride + c] = (x: x, winding: ew)
                        lineCounts[line] = c + 1
                    }
                }
            }
            for line in 0 ..< Self.lines {
                let cCount = lineCounts[line]
                if cCount < 2 { continue }
                let base = line * stride
                if cCount == 2 {
                    let x0 = lineData[base].x, x1 = lineData[base + 1].x
                    accumulateUnit(from: x0 < x1 ? x0 : x1, to: x0 < x1 ? x1 : x0, width: width, widthD: widthD, left: &left, right: &right, parts: &parts, spans: &spans)
                    continue
                }
                for i in 1 ..< cCount {
                    let item = lineData[base + i]
                    var j = i
                    while j > 0 && lineData[base + j - 1].x > item.x {
                        lineData[base + j] = lineData[base + j - 1]
                        j -= 1
                    }
                    if j != i { lineData[base + j] = item }
                }
                if isEvenOdd {
                    var idx = 0
                    while idx + 1 < cCount {
                        accumulateUnit(from: lineData[base + idx].x, to: lineData[base + idx + 1].x, width: width, widthD: widthD, left: &left, right: &right, parts: &parts, spans: &spans)
                        idx += 2
                    }
                } else {
                    var winding = 0
                    for idx in 0 ..< cCount - 1 {
                        winding += lineData[base + idx].winding
                        guard winding != 0 else { continue }
                        accumulateUnit(from: lineData[base + idx].x, to: lineData[base + idx + 1].x, width: width, widthD: widthD, left: &left, right: &right, parts: &parts, spans: &spans)
                    }
                }
            }
        }
        guard left < right else { return width ..< width }
        let invLines = 1 / Float(Self.lines)
        var level: Float = 0
        for column in left ... right {
            level += spans[column]
            parts[column] = (parts[column] + level) * invLines
            spans[column] = 0
        }
        return left ..< right
    }

    mutating func forEachRow(_ visit: (_ row: Int, _ columns: Range<Int>, _ full: Range<Int>, _ values: [Float]) -> Void) {
        guard !edges.isEmpty else { return }
        let width = self.width, height = self.height, isEvenOdd = self.isEvenOdd
        let widthD = Double(width), invLines = 1 / Float(Self.lines)
        let edges = self.edges
        let edgeNext = self.edgeNext
        let subY = Self.subY
        let maxRow = self.maxRow
        var bucketHead = self.bucketHead; self.bucketHead = []
        var active = self.active; self.active = []
        var rowEdges = self.rowEdges; self.rowEdges = []
        var crossings = self.crossings; self.crossings = []
        var lineCounts = self.lineCounts; self.lineCounts = []
        var lineData = self.lineData; self.lineData = []
        var pairs = self.pairs; self.pairs = []
        var parts = self.parts; self.parts = []
        var spans = self.spans; self.spans = []
        defer {
            self.bucketHead = bucketHead
            self.active = active
            self.rowEdges = rowEdges
            self.crossings = crossings
            self.lineCounts = lineCounts
            self.lineData = lineData
            self.pairs = pairs
            self.parts = parts
            self.spans = spans
            self.minRow = Int.max
            self.maxRow = -1
        }
        active.removeAll(keepingCapacity: true)
        var row = self.minRow
        while row < height, row <= maxRow || !active.isEmpty {
            let rowD = Double(row)
            var kept = 0
            for index in 0 ..< active.count where active[index].bottom > rowD {
                if kept != index { active[kept] = active[index] }
                kept += 1
            }
            if kept < active.count { active.removeLast(active.count - kept) }
            if row <= maxRow {
                var eIdx = bucketHead[row]
                if eIdx >= 0 {
                    bucketHead[row] = -1
                    repeat {
                        let e = edges[eIdx]
                        if e.bottom > rowD { active.append(e) }
                        eIdx = edgeNext[eIdx]
                    } while eIdx >= 0
                }
            }
            let activeCount = active.count
            guard activeCount > 0 else {
                row += 1
                while row <= maxRow && bucketHead[row] < 0 { row += 1 }
                if row > maxRow { break }
                continue
            }
            let yFirst = rowD + 0.03125, yLast = rowD + 0.96875
            var fullMonotonic = activeCount >= 2, allVertical = true
            if fullMonotonic {
                for i in 0 ..< activeCount {
                    let e = active[i]
                    if e.top > yFirst || yLast >= e.bottom {
                        fullMonotonic = false
                        break
                    }
                    if e.slope != 0 { allVertical = false }
                }
            }
            if fullMonotonic {
                let middle = rowD + 0.5
                for i in 1 ..< activeCount {
                    let edge = active[i], key = edge.crossing(middle)
                    var j = i
                    while j > 0 && active[j - 1].crossing(middle) > key {
                        active[j] = active[j - 1]
                        j -= 1
                    }
                    if j != i { active[j] = edge }
                }
                var prevFirst = -Double.infinity, prevLast = -Double.infinity
                for i in 0 ..< activeCount {
                    let e = active[i]
                    let xFirst = e.crossing(yFirst), xLast = e.crossing(yLast)
                    if xFirst < prevFirst || xLast < prevLast {
                        fullMonotonic = false
                        break
                    }
                    prevFirst = xFirst
                    prevLast = xLast
                }
            }
            if fullMonotonic {
                pairs.removeAll(keepingCapacity: true)
                var winding = 0
                for i in 0 ..< activeCount - 1 {
                    winding += active[i].winding
                    guard isEvenOdd ? (i & 1 == 0) : winding != 0 else { continue }
                    pairs.append((i, i + 1))
                }
                if pairs.count == 1 {
                    let pair = pairs[0]
                    if allVertical {
                        let from = max(0, min(widthD, active[pair.0].x)), to = max(0, min(widthD, active[pair.1].x))
                        if to > from {
                            let start = Int(from), end = Int(to)
                            let left = start, right = min(width, end + 1)
                            if start == end {
                                parts[start] = Float(to - from)
                                visit(row, left ..< right, left ..< left, parts)
                                parts[start] = 0
                            } else {
                                let fullStart = from == Double(start) ? start : start + 1
                                let fullEnd = end
                                if fullStart > start { parts[start] = Float(Double(start + 1) - from) }
                                if end < right { parts[end] = Float(to - Double(end)) }
                                visit(row, left ..< right, fullStart < fullEnd ? fullStart ..< fullEnd : left ..< left, parts)
                                if fullStart > start { parts[start] = 0 }
                                if end < right { parts[end] = 0 }
                            }
                        }
                        row += 1
                        continue
                    }
                    let eL = active[pair.0], eR = active[pair.1]
                    let xL0 = eL.crossing(yFirst), xL1 = eL.crossing(yLast)
                    let xR0 = eR.crossing(yFirst), xR1 = eR.crossing(yLast)
                    if max(xR0, xR1) > 0 && min(xL0, xL1) < widthD {
                        let xLMax = max(xL0, xL1), xRMin = min(xR0, xR1)
                        let fullStart = xLMax < -1e-9 ? 0 : min(width, Int(max(0, xLMax)) + 1)
                        let fullEnd = xRMin > widthD + 1e-9 ? width : max(0, Int(min(widthD, xRMin)) - 1)
                        if fullStart < fullEnd {
                            if fullStart == 0 && fullEnd == width {
                                visit(row, 0 ..< width, 0 ..< width, parts)
                                row += 1
                                continue
                            }
                            var left = fullStart == 0 ? 0 : width
                            var right = fullEnd == width ? width : 0
                            for line in 0 ..< Self.lines {
                                let y = rowD + subY[line]
                                if fullStart > 0 {
                                    let from = max(0, min(widthD, eL.crossing(y)))
                                    let start = Int(from)
                                    if start < left { left = start }
                                    parts[start] += Float(Double(start + 1) - from)
                                    if start + 1 < fullStart {
                                        spans[start + 1] += 1
                                        spans[fullStart] -= 1
                                    }
                                }
                                if fullEnd < width {
                                    let to = max(0, min(widthD, eR.crossing(y)))
                                    let end = Int(to)
                                    let r = min(width, end + 1)
                                    if r > right { right = r }
                                    spans[fullEnd] += 1
                                    spans[end] -= 1
                                    if end < width { parts[end] += Float(to - Double(end)) }
                                }
                            }
                            if left < fullStart {
                                var level: Float = 0
                                for column in left ..< fullStart {
                                    level += spans[column]
                                    parts[column] = (parts[column] + level) * invLines
                                    spans[column] = 0
                                }
                                spans[fullStart] = 0
                            }
                            if fullEnd < right {
                                var level: Float = 0
                                for column in fullEnd ... right {
                                    level += spans[column]
                                    parts[column] = (parts[column] + level) * invLines
                                    spans[column] = 0
                                }
                            }
                            visit(row, left ..< right, fullStart ..< fullEnd, parts)
                            if left < fullStart {
                                for column in left ..< fullStart { parts[column] = 0 }
                            }
                            if fullEnd < right {
                                for column in fullEnd ... right { parts[column] = 0 }
                            }
                            row += 1
                            continue
                        }
                    } else {
                        row += 1
                        continue
                    }
                }
                var left = width, right = 0
                for pair in pairs {
                    let eL = active[pair.0], eR = active[pair.1]
                    let xL0 = eL.crossing(yFirst), xL1 = eL.crossing(yLast)
                    let xR0 = eR.crossing(yFirst), xR1 = eR.crossing(yLast)
                    guard max(xR0, xR1) > 0, min(xL0, xL1) < widthD else { continue }
                    for line in 0 ..< Self.lines {
                        let y = rowD + subY[line]
                        Self.accumulateUnit(from: eL.crossing(y), to: eR.crossing(y), width: width, widthD: widthD, left: &left, right: &right, parts: &parts, spans: &spans)
                    }
                }
                if left < right {
                    var level: Float = 0
                    for column in left ... right {
                        level += spans[column]
                        parts[column] = (parts[column] + level) * invLines
                        spans[column] = 0
                    }
                    visit(row, left ..< right, left ..< left, parts)
                    for column in left ... right { parts[column] = 0 }
                }
            } else {
                let cols = Self.rasterizeComplexRow(
                    rowD: rowD,
                    yFirst: yFirst,
                    yLast: yLast,
                    width: width,
                    widthD: widthD,
                    isEvenOdd: isEvenOdd,
                    active: active,
                    activeCount: activeCount,
                    rowEdges: &rowEdges,
                    crossings: &crossings,
                    lineCounts: &lineCounts,
                    lineData: &lineData,
                    parts: &parts,
                    spans: &spans
                )
                if !cols.isEmpty {
                    visit(row, cols, cols.lowerBound ..< cols.lowerBound, parts)
                    for column in cols.lowerBound ... cols.upperBound { parts[column] = 0 }
                }
            }
            row += 1
        }
        if row <= maxRow {
            for r in row ... maxRow { bucketHead[r] = -1 }
        }
    }
}

struct SvgSampler {
    private let pixels: [UInt8]
    private let width: Int, height: Int, bytesPerRow: Int
    private let widthD: Double, heightD: Double
    let samples: Int
    private let step: Double, subStep: Double, halfSamples: Double, sampleCount: Float

    init(_ image: SvgImage, step: Double) {
        pixels = image.pixels
        (width, height, bytesPerRow) = (image.width, image.height, image.bytesPerRow)
        (widthD, heightD) = (Double(image.width), Double(image.height))
        self.step = step.isFinite ? step : 1
        samples = Int(max(1, min(16, self.step.rounded(.up))))
        subStep = self.step / Double(samples)
        halfSamples = Double(samples) / 2
        sampleCount = Float(samples * samples)
    }

    @inline(__always)
    func color(_ u: Double, _ v: Double) -> SIMD4<Float> {
        var sum = SIMD4<Float>.zero
        let baseX = u * widthD - 0.5, baseY = v * heightD - 0.5
        for row in 0 ..< samples {
            let y = baseY + (Double(row) + 0.5 - halfSamples) * subStep
            guard y > -1, y < heightD else { continue }
            let top = y.rounded(.down), fy = Float(y - top), r0 = Int(top), r1 = r0 + 1
            let row0Valid = r0 >= 0 && r0 < height, row1Valid = r1 >= 0 && r1 < height
            let row0Base = r0 * bytesPerRow, row1Base = r1 * bytesPerRow
            let invFy = 1 - fy
            for column in 0 ..< samples {
                let x = baseX + (Double(column) + 0.5 - halfSamples) * subStep
                guard x > -1, x < widthD else { continue }
                let left = x.rounded(.down), fx = Float(x - left), c0 = Int(left), c1 = c0 + 1
                let invFx = 1 - fx
                if row0Valid && row1Valid && c0 >= 0 && c1 < width {
                    let s00 = row0Base + c0 * 4, s10 = row0Base + c1 * 4
                    let s01 = row1Base + c0 * 4, s11 = row1Base + c1 * 4
                    let p00 = SIMD4(Float(pixels[s00]), Float(pixels[s00 + 1]), Float(pixels[s00 + 2]), Float(pixels[s00 + 3])) / 255
                    let p10 = SIMD4(Float(pixels[s10]), Float(pixels[s10 + 1]), Float(pixels[s10 + 2]), Float(pixels[s10 + 3])) / 255
                    let p01 = SIMD4(Float(pixels[s01]), Float(pixels[s01 + 1]), Float(pixels[s01 + 2]), Float(pixels[s01 + 3])) / 255
                    let p11 = SIMD4(Float(pixels[s11]), Float(pixels[s11 + 1]), Float(pixels[s11 + 2]), Float(pixels[s11 + 3])) / 255
                    sum += (p00 * invFx + p10 * fx) * invFy + (p01 * invFx + p11 * fx) * fy
                } else {
                    let upper = pixel(c0, r0) * invFx + pixel(c1, r0) * fx
                    let lower = pixel(c0, r1) * invFx + pixel(c1, r1) * fx
                    sum += upper * invFy + lower * fy
                }
            }
        }
        return sum / sampleCount
    }

    @inline(__always)
    func alpha(_ u: Double, _ v: Double) -> Float {
        var sum: Float = 0
        let baseX = u * widthD - 0.5, baseY = v * heightD - 0.5
        for row in 0 ..< samples {
            let y = baseY + (Double(row) + 0.5 - halfSamples) * subStep
            guard y > -1, y < heightD else { continue }
            let top = y.rounded(.down), fy = Float(y - top), r0 = Int(top), r1 = r0 + 1
            let row0Valid = r0 >= 0 && r0 < height, row1Valid = r1 >= 0 && r1 < height
            let row0Base = r0 * bytesPerRow + 3, row1Base = r1 * bytesPerRow + 3
            let invFy = 1 - fy
            for column in 0 ..< samples {
                let x = baseX + (Double(column) + 0.5 - halfSamples) * subStep
                guard x > -1, x < widthD else { continue }
                let left = x.rounded(.down), fx = Float(x - left), c0 = Int(left), c1 = c0 + 1
                let invFx = 1 - fx
                if row0Valid && row1Valid && c0 >= 0 && c1 < width {
                    let b00 = pixels[row0Base + c0 * 4], b10 = pixels[row0Base + c1 * 4]
                    let b01 = pixels[row1Base + c0 * 4], b11 = pixels[row1Base + c1 * 4]
                    if (b00 | b10 | b01 | b11) == 0 { continue }
                    sum += ((Float(b00) * invFx + Float(b10) * fx) * invFy + (Float(b01) * invFx + Float(b11) * fx) * fy) / 255
                } else {
                    let upper = pixelAlpha(c0, r0) * invFx + pixelAlpha(c1, r0) * fx
                    let lower = pixelAlpha(c0, r1) * invFx + pixelAlpha(c1, r1) * fx
                    sum += upper * invFy + lower * fy
                }
            }
        }
        return sum / sampleCount
    }

    @inline(__always)
    private func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        guard x >= 0, y >= 0, x < width, y < height else { return .zero }
        let start = y * bytesPerRow + x * 4
        return SIMD4(Float(pixels[start]), Float(pixels[start + 1]), Float(pixels[start + 2]), Float(pixels[start + 3])) / 255
    }

    @inline(__always)
    private func pixelAlpha(_ x: Int, _ y: Int) -> Float {
        guard x >= 0, y >= 0, x < width, y < height else { return 0 }
        return Float(pixels[y * bytesPerRow + x * 4 + 3]) / 255
    }
}
