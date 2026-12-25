import Foundation

enum SvgShade {
    case solid(SIMD4<Float>), ramp(SvgRamp)

    var ink: SIMD4<Float>? { if case let .solid(ink) = self { ink } else { nil } }
    var ramp: SvgRamp? { if case let .ramp(ramp) = self { ramp } else { nil } }
    var isVisible: Bool { ink.map { $0.w > 0 } ?? true }

    static func tint(_ tint: SvgTint, opacity: Float) -> SvgShade { .solid(svgInk(tint, opacity)) }

    func color(_ column: Int, _ row: Int) -> SIMD4<Float> {
        switch self {
        case let .solid(ink): ink
        case let .ramp(ramp): ramp.color(column, row)
        }
    }
}

private func svgInk(_ tint: SvgTint, _ opacity: Float) -> SIMD4<Float> {
    let alpha = tint.w * opacity
    return SIMD4(tint.x * alpha, tint.y * alpha, tint.z * alpha, alpha)
}

struct SvgRamp {
    typealias Stop = (offset: Double, tint: SvgTint)

    enum Spread {
        case pad, reflect, again
    }

    enum Shape {
        case linear(from: SvgPoint, to: SvgPoint)
        case radial(center: SvgPoint, radius: Double, focus: SvgPoint, focusRadius: Double)
    }

    private let stops: [Stop], spread: Spread, opacity: Float
    private let originStart: SvgPoint, across: SvgPoint, down: SvgPoint
    private let isRadial: Bool
    private let way: SvgPoint, radius: Double, growth: Double, square: Double
    private let acrossWay: Double, acrossSquare: Double, linearStep: Double
    private let radiusGrowth: Double, radiusSquared: Double
    private let firstStop: Stop, lastStop: Stop, twoStopWidth: Double, twoStopDelta: SvgTint
    private let isUnitTwoStop: Bool, isOpaque: Bool, isZeroSquare: Bool, isNegativeSquare: Bool
    private let firstInk: SIMD4<Float>, lastInk: SIMD4<Float>
    private let firstBytes: (UInt8, UInt8, UInt8, UInt8), lastBytes: (UInt8, UInt8, UInt8, UInt8)
    private let stopDeltas: [SvgTint], stopWidths: [Double]

    init?(_ shape: Shape, _ stops: [Stop], _ spread: Spread, opacity: Float, matrix: AffineTransform) {
        guard let back = matrix.inverted(), [back.m11, back.m12, back.m21, back.m22, back.tX, back.tY].allSatisfy(\.isFinite), !stops.isEmpty else { return nil }
        (self.stops, self.spread, self.opacity) = (stops, spread, opacity)
        (across, down) = (SvgPoint(Double(back.m11), Double(back.m12)), SvgPoint(Double(back.m21), Double(back.m22)))
        let origin = SvgPoint(Double(back.tX), Double(back.tY)) + (across + down) / 2
        let start: SvgPoint
        switch shape {
        case let .linear(from, to):
            (isRadial, start, way, radius, growth) = (false, from, to - from, 0, 0)
            square = (way * way).sum()
        case let .radial(center, radius, focus, focusRadius):
            (isRadial, start, way, self.radius, growth) = (true, focus, center - focus, focusRadius, radius - focusRadius)
            square = (way * way).sum() - growth * growth
        }
        guard square.isFinite, isRadial || square > 0 else { return nil }
        originStart = origin - start
        acrossWay = (across * way).sum()
        acrossSquare = (across * across).sum()
        linearStep = isRadial ? 0 : acrossWay / square
        radiusGrowth = radius * growth
        radiusSquared = radius * radius
        firstStop = stops[0]
        lastStop = stops[stops.count - 1]
        twoStopWidth = stops.count == 2 ? lastStop.offset - firstStop.offset : 0
        twoStopDelta = stops.count == 2 ? lastStop.tint - firstStop.tint : .zero
        isUnitTwoStop = stops.count == 2 && firstStop.offset == 0 && lastStop.offset == 1
        isOpaque = opacity >= 1 && stops.allSatisfy { $0.tint.w >= 1 }
        isZeroSquare = abs(square) < 1e-12
        isNegativeSquare = square < 0
        firstInk = svgInk(firstStop.tint, opacity)
        lastInk = svgInk(lastStop.tint, opacity)
        firstBytes = Self.bytes(firstInk)
        lastBytes = Self.bytes(lastInk)
        if stops.count > 2 {
            var deltas: [SvgTint] = [], widths: [Double] = []
            deltas.reserveCapacity(stops.count - 1)
            widths.reserveCapacity(stops.count - 1)
            for i in 0 ..< stops.count - 1 {
                deltas.append(stops[i + 1].tint - stops[i].tint)
                widths.append(stops[i + 1].offset - stops[i].offset)
            }
            (stopDeltas, stopWidths) = (deltas, widths)
        } else {
            (stopDeltas, stopWidths) = ([], [])
        }
    }

    @inline(__always)
    private static func bytes(_ color: SIMD4<Float>) -> (UInt8, UInt8, UInt8, UInt8) {
        (
            UInt8(max(0, min(255, (color.x * 255).rounded()))),
            UInt8(max(0, min(255, (color.y * 255).rounded()))),
            UInt8(max(0, min(255, (color.z * 255).rounded()))),
            UInt8(max(0, min(255, (color.w * 255).rounded())))
        )
    }

    @inline(__always)
    private static func writeOrBlend(_ color: SIMD4<Float>, _ pixels: inout [UInt8], at index: Int) {
        if color.w >= 1 || (pixels[index] | pixels[index + 1] | pixels[index + 2] | pixels[index + 3]) == 0 {
            pixels[index] = UInt8(max(0, min(255, (color.x * 255).rounded())))
            pixels[index + 1] = UInt8(max(0, min(255, (color.y * 255).rounded())))
            pixels[index + 2] = UInt8(max(0, min(255, (color.z * 255).rounded())))
            pixels[index + 3] = UInt8(max(0, min(255, (color.w * 255).rounded())))
        } else {
            let rest = 1 - color.w
            pixels[index] = UInt8(max(0, min(255, (color.x * 255 + Float(pixels[index]) * rest).rounded())))
            pixels[index + 1] = UInt8(max(0, min(255, (color.y * 255 + Float(pixels[index + 1]) * rest).rounded())))
            pixels[index + 2] = UInt8(max(0, min(255, (color.z * 255 + Float(pixels[index + 2]) * rest).rounded())))
            pixels[index + 3] = UInt8(max(0, min(255, (color.w * 255 + Float(pixels[index + 3]) * rest).rounded())))
        }
    }

    func color(_ column: Int, _ row: Int) -> SIMD4<Float> {
        let rowOrigin = originStart + down * Double(row), col = Double(column)
        let place: Double
        if isRadial {
            let half = (rowOrigin * way).sum() + radiusGrowth + acrossWay * col
            let rest = (rowOrigin * rowOrigin).sum() - radiusSquared + col * (2 * (rowOrigin * across).sum() + acrossSquare * col)
            guard let hit = ring(half: half, rest: rest) else { return .zero }
            place = hit
        } else {
            place = (rowOrigin * way).sum() / square + linearStep * col
        }
        return sample(place)
    }

    func paintRow(
        _ row: Int,
        columns: Range<Int>,
        full: Range<Int>,
        values: [Float],
        veil: [UInt8]?,
        pixels: inout [UInt8],
        rowBase: Int
    ) {
        let rowOrigin = originStart + down * Double(row)
        if isRadial {
            let halfBase = (rowOrigin * way).sum() + radiusGrowth
            let rest0 = (rowOrigin * rowOrigin).sum() - radiusSquared
            let rest1 = 2 * (rowOrigin * across).sum()
            if let veil {
                paintRadialMasked(columns: columns, full: full, values: values, veil: veil, pixels: &pixels, rowBase: rowBase, halfBase: halfBase, rest0: rest0, rest1: rest1)
            } else {
                paintRadialUnmasked(columns: columns, full: full, values: values, pixels: &pixels, rowBase: rowBase, halfBase: halfBase, rest0: rest0, rest1: rest1)
            }
        } else {
            let linearStart = (rowOrigin * way).sum() / square
            if let veil {
                paintLinearMasked(columns: columns, full: full, values: values, veil: veil, pixels: &pixels, rowBase: rowBase, linearStart: linearStart)
            } else {
                paintLinearUnmasked(columns: columns, full: full, values: values, pixels: &pixels, rowBase: rowBase, linearStart: linearStart)
            }
        }
    }

    private func paintLinearUnmasked(
        columns: Range<Int>,
        full: Range<Int>,
        values: [Float],
        pixels: inout [UInt8],
        rowBase: Int,
        linearStart: Double
    ) {
        let step = linearStep
        if columns.lowerBound < full.lowerBound {
            for column in columns.lowerBound ..< full.lowerBound {
                let raw = values[column]
                guard raw > 0 else { continue }
                let color = sample(linearStart + step * Double(column)) * min(1, raw)
                Self.writeOrBlend(color, &pixels, at: (rowBase + column) * 4)
            }
        }
        if !full.isEmpty {
            if spread == .pad && stops.count == 2 && isOpaque && linearStart.isFinite && step.isFinite {
                let fOff = firstStop.offset, lOff = lastStop.offset
                let fTint = firstStop.tint, dTint = twoStopDelta
                let unit = isUnitTwoStop, invW = twoStopWidth
                let fb = firstBytes, lb = lastBytes
                var index = (rowBase + full.lowerBound) * 4
                for column in full {
                    let place = linearStart + step * Double(column)
                    if place < fOff {
                        pixels[index] = fb.0
                        pixels[index + 1] = fb.1
                        pixels[index + 2] = fb.2
                        pixels[index + 3] = fb.3
                    } else if place >= lOff {
                        pixels[index] = lb.0
                        pixels[index + 1] = lb.1
                        pixels[index + 2] = lb.2
                        pixels[index + 3] = lb.3
                    } else {
                        let t = unit ? Float(place) : (invW > 0 ? Float((place - fOff) / invW) : 0)
                        let tint = fTint + dTint * t
                        pixels[index] = UInt8(max(0, min(255, (tint.x * 255).rounded())))
                        pixels[index + 1] = UInt8(max(0, min(255, (tint.y * 255).rounded())))
                        pixels[index + 2] = UInt8(max(0, min(255, (tint.z * 255).rounded())))
                        pixels[index + 3] = 255
                    }
                    index += 4
                }
            } else if isOpaque {
                var index = (rowBase + full.lowerBound) * 4
                for column in full {
                    let color = sample(linearStart + step * Double(column))
                    pixels[index] = UInt8(max(0, min(255, (color.x * 255).rounded())))
                    pixels[index + 1] = UInt8(max(0, min(255, (color.y * 255).rounded())))
                    pixels[index + 2] = UInt8(max(0, min(255, (color.z * 255).rounded())))
                    pixels[index + 3] = UInt8(max(0, min(255, (color.w * 255).rounded())))
                    index += 4
                }
            } else {
                var index = (rowBase + full.lowerBound) * 4
                for column in full {
                    Self.writeOrBlend(sample(linearStart + step * Double(column)), &pixels, at: index)
                    index += 4
                }
            }
        }
        if full.upperBound < columns.upperBound {
            for column in full.upperBound ..< columns.upperBound {
                let raw = values[column]
                guard raw > 0 else { continue }
                let color = sample(linearStart + step * Double(column)) * min(1, raw)
                Self.writeOrBlend(color, &pixels, at: (rowBase + column) * 4)
            }
        }
    }

    private func paintLinearMasked(
        columns: Range<Int>,
        full: Range<Int>,
        values: [Float],
        veil: [UInt8],
        pixels: inout [UInt8],
        rowBase: Int,
        linearStart: Double
    ) {
        let step = linearStep
        if columns.lowerBound < full.lowerBound {
            for column in columns.lowerBound ..< full.lowerBound {
                let raw = values[column]
                guard raw > 0 else { continue }
                let place = rowBase + column
                let v = veil[place]
                guard v > 0 else { continue }
                let cover = min(1, raw) * (Float(v) / 255)
                if cover > 0 { Self.writeOrBlend(sample(linearStart + step * Double(column)) * cover, &pixels, at: place * 4) }
            }
        }
        if !full.isEmpty {
            for column in full {
                let place = rowBase + column
                let v = veil[place]
                guard v > 0 else { continue }
                let color = v == 255 ? sample(linearStart + step * Double(column)) : sample(linearStart + step * Double(column)) * (Float(v) / 255)
                Self.writeOrBlend(color, &pixels, at: place * 4)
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
                if cover > 0 { Self.writeOrBlend(sample(linearStart + step * Double(column)) * cover, &pixels, at: place * 4) }
            }
        }
    }

    private func paintRadialUnmasked(
        columns: Range<Int>,
        full: Range<Int>,
        values: [Float],
        pixels: inout [UInt8],
        rowBase: Int,
        halfBase: Double,
        rest0: Double,
        rest1: Double
    ) {
        let aWay = acrossWay, aSq = acrossSquare
        if columns.lowerBound < full.lowerBound {
            for column in columns.lowerBound ..< full.lowerBound {
                let raw = values[column]
                guard raw > 0 else { continue }
                let col = Double(column)
                guard let hit = ring(half: halfBase + aWay * col, rest: rest0 + col * (rest1 + aSq * col)) else { continue }
                Self.writeOrBlend(sample(hit) * min(1, raw), &pixels, at: (rowBase + column) * 4)
            }
        }
        if !full.isEmpty {
            var index = (rowBase + full.lowerBound) * 4
            if spread == .pad && !isZeroSquare && isNegativeSquare && (stops.count == 2 || stops.count == 3) {
                let sq = square, rad = radius, gr = growth, op = opacity
                let fStop = firstStop, lStop = lastStop, fInk = firstInk, lInk = lastInk
                let isTwo = stops.count == 2
                let midStop = isTwo ? lStop : stops[1]
                let d0 = isTwo ? twoStopDelta : stopDeltas[0], w0 = isTwo ? twoStopWidth : stopWidths[0]
                let d1 = isTwo ? twoStopDelta : stopDeltas[1], w1 = isTwo ? twoStopWidth : stopWidths[1]
                let unit = isUnitTwoStop
                for column in full {
                    let col = Double(column)
                    let half = halfBase + aWay * col
                    let rest = rest0 + col * (rest1 + aSq * col)
                    let root = half * half - sq * rest
                    if root >= 0 {
                        let delta = root.squareRoot()
                        let high = (half - delta) / sq
                        let hit: Double?
                        if rad + high * gr >= 0 {
                            hit = high
                        } else {
                            let low = (half + delta) / sq
                            hit = rad + low * gr >= 0 ? low : nil
                        }
                        if let place = hit, place.isFinite {
                            let color: SIMD4<Float>
                            if place < fStop.offset {
                                color = fInk
                            } else if place >= lStop.offset {
                                color = lInk
                            } else if isTwo {
                                let tint = unit ? fStop.tint + d0 * Float(place) : (w0 > 0 ? fStop.tint + d0 * Float((place - fStop.offset) / w0) : fStop.tint)
                                color = svgInk(tint, op)
                            } else if place < midStop.offset {
                                let tint = w0 > 0 ? fStop.tint + d0 * Float((place - fStop.offset) / w0) : fStop.tint
                                color = svgInk(tint, op)
                            } else {
                                let tint = w1 > 0 ? midStop.tint + d1 * Float((place - midStop.offset) / w1) : midStop.tint
                                color = svgInk(tint, op)
                            }
                            Self.writeOrBlend(color, &pixels, at: index)
                        }
                    }
                    index += 4
                }
            } else if isOpaque {
                for column in full {
                    let col = Double(column)
                    if let hit = ring(half: halfBase + aWay * col, rest: rest0 + col * (rest1 + aSq * col)) {
                        let color = sample(hit)
                        pixels[index] = UInt8(max(0, min(255, (color.x * 255).rounded())))
                        pixels[index + 1] = UInt8(max(0, min(255, (color.y * 255).rounded())))
                        pixels[index + 2] = UInt8(max(0, min(255, (color.z * 255).rounded())))
                        pixels[index + 3] = UInt8(max(0, min(255, (color.w * 255).rounded())))
                    }
                    index += 4
                }
            } else {
                for column in full {
                    let col = Double(column)
                    if let hit = ring(half: halfBase + aWay * col, rest: rest0 + col * (rest1 + aSq * col)) {
                        Self.writeOrBlend(sample(hit), &pixels, at: index)
                    }
                    index += 4
                }
            }
        }
        if full.upperBound < columns.upperBound {
            for column in full.upperBound ..< columns.upperBound {
                let raw = values[column]
                guard raw > 0 else { continue }
                let col = Double(column)
                guard let hit = ring(half: halfBase + aWay * col, rest: rest0 + col * (rest1 + aSq * col)) else { continue }
                Self.writeOrBlend(sample(hit) * min(1, raw), &pixels, at: (rowBase + column) * 4)
            }
        }
    }

    private func paintRadialMasked(
        columns: Range<Int>,
        full: Range<Int>,
        values: [Float],
        veil: [UInt8],
        pixels: inout [UInt8],
        rowBase: Int,
        halfBase: Double,
        rest0: Double,
        rest1: Double
    ) {
        let aWay = acrossWay, aSq = acrossSquare
        if columns.lowerBound < full.lowerBound {
            for column in columns.lowerBound ..< full.lowerBound {
                let raw = values[column]
                guard raw > 0 else { continue }
                let place = rowBase + column
                let v = veil[place]
                guard v > 0 else { continue }
                let col = Double(column)
                guard let hit = ring(half: halfBase + aWay * col, rest: rest0 + col * (rest1 + aSq * col)) else { continue }
                let cover = min(1, raw) * (Float(v) / 255)
                if cover > 0 { Self.writeOrBlend(sample(hit) * cover, &pixels, at: place * 4) }
            }
        }
        if !full.isEmpty {
            for column in full {
                let place = rowBase + column
                let v = veil[place]
                guard v > 0 else { continue }
                let col = Double(column)
                guard let hit = ring(half: halfBase + aWay * col, rest: rest0 + col * (rest1 + aSq * col)) else { continue }
                let color = v == 255 ? sample(hit) : sample(hit) * (Float(v) / 255)
                Self.writeOrBlend(color, &pixels, at: place * 4)
            }
        }
        if full.upperBound < columns.upperBound {
            for column in full.upperBound ..< columns.upperBound {
                let raw = values[column]
                guard raw > 0 else { continue }
                let place = rowBase + column
                let v = veil[place]
                guard v > 0 else { continue }
                let col = Double(column)
                guard let hit = ring(half: halfBase + aWay * col, rest: rest0 + col * (rest1 + aSq * col)) else { continue }
                let cover = min(1, raw) * (Float(v) / 255)
                if cover > 0 { Self.writeOrBlend(sample(hit) * cover, &pixels, at: place * 4) }
            }
        }
    }

    @inline(__always)
    private func sample(_ rawPlace: Double) -> SIMD4<Float> {
        guard rawPlace.isFinite else { return .zero }
        var place = rawPlace
        switch spread {
        case .pad: break
        case .again: place -= place.rounded(.down)
        case .reflect:
            place = abs(place).truncatingRemainder(dividingBy: 2)
            if place > 1 { place = 2 - place }
        }
        let count = stops.count
        if count == 1 || place < firstStop.offset {
            return firstInk
        }
        if place >= lastStop.offset {
            return lastInk
        }
        if count == 2 {
            let tint = isUnitTwoStop ? firstStop.tint + twoStopDelta * Float(place) : (twoStopWidth > 0 ? firstStop.tint + twoStopDelta * Float((place - firstStop.offset) / twoStopWidth) : firstStop.tint)
            return svgInk(tint, opacity)
        }
        if count == 3 {
            let mid = stops[1]
            let prev = place < mid.offset ? 0 : 1
            let before = prev == 0 ? firstStop : mid, width = stopWidths[prev]
            let tint = width > 0 ? before.tint + stopDeltas[prev] * Float((place - before.offset) / width) : before.tint
            return svgInk(tint, opacity)
        }
        var low = 0, high = count
        while low < high {
            let middle = (low + high) >> 1
            if stops[middle].offset <= place { low = middle + 1 } else { high = middle }
        }
        let prev = max(0, low - 1)
        let before = stops[prev], width = prev < stopWidths.count ? stopWidths[prev] : 0
        let tint = width > 0 ? before.tint + stopDeltas[prev] * Float((place - before.offset) / width) : before.tint
        return svgInk(tint, opacity)
    }

    @inline(__always)
    private func ring(half: Double, rest: Double) -> Double? {
        if isZeroSquare {
            let place = rest / (2 * half)
            return half != 0 && radius + place * growth >= 0 ? place : nil
        }
        let root = half * half - square * rest
        guard root >= 0 else { return nil }
        let delta = root.squareRoot()
        if isNegativeSquare {
            let high = (half - delta) / square
            if radius + high * growth >= 0 { return high }
            let low = (half + delta) / square
            return radius + low * growth >= 0 ? low : nil
        }
        let high = (half + delta) / square
        if radius + high * growth >= 0 { return high }
        let low = (half - delta) / square
        return radius + low * growth >= 0 ? low : nil
    }
}
