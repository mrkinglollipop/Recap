import XCTest
import PDFKit
import QuickLook
@testable import Recap

/// RGBA pixels of a decoded image, for the "not a placeholder" checks.
struct Pixels {
    let width: Int, height: Int
    private let bytes: [UInt8]
    init?(png: Data) {
        guard let cg = UIImage(data: png)?.cgImage else { return nil }
        let w = cg.width, h = cg.height
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        width = w; height = h; bytes = buffer
    }
    func rgba(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8, UInt8) {
        let i = (y * width + x) * 4
        return (bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3])
    }
    func isWhite(_ x: Int, _ y: Int, tolerance: UInt8 = 12) -> Bool {
        let p = rgba(x, y)
        return p.3 == 255 && p.0 >= 255 - tolerance && p.1 >= 255 - tolerance && p.2 >= 255 - tolerance
    }
    /// Share of pixels in the rectangle that are not (nearly) white.
    func inkShare(_ rect: CGRect) -> Double {
        var ink = 0, total = 0
        for y in Int(rect.minY)..<min(height, Int(rect.maxY)) { for x in Int(rect.minX)..<min(width, Int(rect.maxX)) { total += 1; if !isWhite(x, y) { ink += 1 } } }
        return total == 0 ? 0 : Double(ink) / Double(total)
    }
    func differingPixels(from other: Pixels, in rect: CGRect) -> Int {
        var count = 0
        for y in Int(rect.minY)..<min(height, Int(rect.maxY)) { for x in Int(rect.minX)..<min(width, Int(rect.maxX)) {
            let a = rgba(x, y), b = other.rgba(x, y)
            if abs(Int(a.0) - Int(b.0)) + abs(Int(a.1) - Int(b.1)) + abs(Int(a.2) - Int(b.2)) > 30 { count += 1 }
        } }
        return count
    }
}

final class ChartRenderTests: XCTestCase {
    private func spec(_ type: String, ys: [Double] = [4, 7, 2, 9], series: Int = 1) -> ChartSpec {
        let names = ["Mon", "Tue", "Wed", "Thu"]
        return ChartSpec(type: ChartSpec.Kind(rawValue: type)!, xLabel: "Day", yLabel: "Mentions",
                         series: (0..<series).map { s in .init(name: "Series \(s + 1)", points: ys.enumerated().map { .init(x: names[$0.offset % 4], y: $0.element + Double(s)) }) })
    }

    /// The plot area in pixels at 1170 × 780: below the title, inside the axis labels.
    private let plotArea = CGRect(x: 90, y: 150, width: 1000, height: 460)

    @MainActor func testPNGOfEveryTypeIsNotAPlaceholder() throws {
        for type in ["bar", "line", "point", "area", "pie"] {
            let data = try ChartRender.render(title: "Mentions by day", spec: spec(type), format: .png)
            let pixels = try XCTUnwrap(Pixels(png: data), type)
            XCTAssertEqual(pixels.width, 1170, type); XCTAssertEqual(pixels.height, 780, type)
            // Opaque white background: corners are white with full alpha.
            for (x, y) in [(2, 2), (1167, 2), (2, 777), (1167, 777)] { XCTAssertTrue(pixels.isWhite(x, y), "\(type) corner \(x),\(y): \(pixels.rgba(x, y))") }
            let share = pixels.inkShare(plotArea)
            print("F3 chart \(type): ink share in the plot area \(String(format: "%.3f", share)), \(data.count) bytes")
            // Real output (Debug, simulator): bar .26, line .034, point .024, area .36, pie .51. The floor is 1.5%,
            // below the sparsest (point), far above a blank plot.
            XCTAssertGreaterThan(share, 0.015, "\(type) draws something in the plot area")
            // The title is drawn too.
            XCTAssertGreaterThan(pixels.inkShare(CGRect(x: 30, y: 30, width: 700, height: 70)), 0.01, "\(type) title")
        }
    }

    /// The same chart with its data swapped differs in each bar's column; a placeholder would not.
    @MainActor func testSwappedBarsGiveDifferentPixels() throws {
        let low = try XCTUnwrap(Pixels(png: try ChartRender.render(title: "Swap", spec: spec("bar", ys: [1, 10]), format: .png)))
        let high = try XCTUnwrap(Pixels(png: try ChartRender.render(title: "Swap", spec: spec("bar", ys: [10, 1]), format: .png)))
        let left = low.differingPixels(from: high, in: CGRect(x: 90, y: 150, width: 480, height: 460))
        let right = low.differingPixels(from: high, in: CGRect(x: 600, y: 150, width: 490, height: 460))
        print("F3 swapped bars: differing pixels left column \(left), right column \(right)")
        XCTAssertGreaterThan(left, 3_000); XCTAssertGreaterThan(right, 3_000)
        // And two different types differ from each other.
        let line = try XCTUnwrap(Pixels(png: try ChartRender.render(title: "Swap", spec: spec("line", ys: [1, 10]), format: .png)))
        XCTAssertGreaterThan(low.differingPixels(from: line, in: plotArea), 1_000)
    }

    /// Fix 6: the ink floor alone can be met by the grid, so every type must also show its data. Swapped data
    /// changes pixels on both sides of the plot for line, point and area; a pie with other proportions changes
    /// its sectors. Thresholds were set from measured output (printed below), well under it.
    @MainActor func testSwappedDataChangesPixelsForEveryType() throws {
        let left = CGRect(x: 90, y: 150, width: 480, height: 460), right = CGRect(x: 600, y: 150, width: 490, height: 460)
        for type in ["line", "point", "area"] {
            let up = try XCTUnwrap(Pixels(png: try ChartRender.render(title: "Swap", spec: spec(type, ys: [1, 10]), format: .png)))
            let down = try XCTUnwrap(Pixels(png: try ChartRender.render(title: "Swap", spec: spec(type, ys: [10, 1]), format: .png)))
            let l = up.differingPixels(from: down, in: left), r = up.differingPixels(from: down, in: right)
            print("F3 swapped \(type): differing pixels left \(l), right \(r)")
            XCTAssertGreaterThan(l, 500, type); XCTAssertGreaterThan(r, 500, type)
        }
        let a = try XCTUnwrap(Pixels(png: try ChartRender.render(title: "Swap", spec: spec("pie", ys: [1, 9, 3, 3]), format: .png)))
        let b = try XCTUnwrap(Pixels(png: try ChartRender.render(title: "Swap", spec: spec("pie", ys: [9, 1, 3, 3]), format: .png)))
        let pie = a.differingPixels(from: b, in: CGRect(x: 0, y: 100, width: 1170, height: 600))
        print("F3 swapped pie: differing pixels \(pie)")
        XCTAssertGreaterThan(pie, 20_000)
    }

    @MainActor func testManySeriesAndPieOfFirstSeriesOnly() throws {
        let pie = try XCTUnwrap(Pixels(png: try ChartRender.render(title: "Pie", spec: spec("pie", series: 3), format: .png)))
        XCTAssertGreaterThan(pie.inkShare(plotArea), 0.02)
        let bars = try XCTUnwrap(Pixels(png: try ChartRender.render(title: "Bars", spec: spec("bar", series: 3), format: .png)))
        XCTAssertGreaterThan(bars.inkShare(plotArea), 0.02)
    }

    /// 256 points in one series: the labels collide at 390 pt (the gap the report records), but the chart still draws.
    @MainActor func testTwoHundredFiftySixPointsStillRender() throws {
        let points = (0..<256).map { ChartSpec.Point(x: "Day \($0)", y: Double($0 % 17)) }
        let data = try ChartRender.render(title: "Many", spec: ChartSpec(type: .bar, series: [.init(name: "s", points: points)]), format: .png)
        let pixels = try XCTUnwrap(Pixels(png: data))
        XCTAssertGreaterThan(pixels.inkShare(plotArea), 0.02)
    }

    @MainActor func testPDFIsVectorWithTheTitleAsText() throws {
        let data = try ChartRender.render(title: "Mentions by day", spec: spec("bar"), format: .pdf)
        let document = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertEqual(document.pageCount, 1)
        let box = try XCTUnwrap(document.page(at: 0)).bounds(for: .mediaBox)
        XCTAssertEqual(box.size, MadeChartView.size)
        let text = document.string ?? ""
        print("F3 chart PDF text: \(text.replacingOccurrences(of: "\n", with: "|"))")
        XCTAssertTrue(text.contains("Mentions by day"), "the title is text, so the PDF is vector, not one image")
        let attributes = document.documentAttributes ?? [:]
        XCTAssertEqual(attributes[PDFDocumentAttribute.titleAttribute] as? String, "Mentions by day")
        XCTAssertEqual(attributes[PDFDocumentAttribute.creatorAttribute] as? String, "Recap")
        let axes = ["Day", "Mentions"].map { text.contains($0) }
        print("F3 chart PDF axis labels extracted (Day, Mentions): \(axes)")
        XCTAssertTrue(text.contains("Mon"), "category labels are text too")
    }

    @MainActor func testQuickLookCanPreviewPNG() async throws {
        let fixture = try MadeFixture()
        let uid = try fixture.add(.chart, spec: MadeFixture.simpleChart)
        let files = fixture.files(renderers: MadeRenderers(chart: { title, spec, format in try await ChartRender.render(title: title, spec: spec, format: format) },
                                                           diagram: { _, _, _ in throw MadeFileError.couldNotMake }))
        let png = try await files.file(uid: uid, format: .png), pdf = try await files.file(uid: uid, format: .pdf)
        XCTAssertTrue(QLPreviewController.canPreview(png as NSURL)); XCTAssertTrue(QLPreviewController.canPreview(pdf as NSURL))
        XCTAssertEqual(fixture.names(uid), [png.lastPathComponent, pdf.lastPathComponent].sorted())
    }
}
