import AppKit
import XCTest
import PDFKit
import Carbon.HIToolbox
@testable import HappyLauncher

final class ToolboxTests: XCTestCase {
    private func temp() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Tools-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func sample(_ width: Int = 80, _ height: Int = 50) throws -> ToolImage {
        let ctx = try ToolImage.bitmap(width,height)
        ctx.setFillColor(CGColor(gray: 1,alpha: 1))
        ctx.fill(CGRect(x:0,y:0,width:width,height:height))
        ctx.setFillColor(CGColor(srgbRed:1,green:0,blue:0,alpha:1))
        ctx.fill(CGRect(x:0,y:height-10,width:12,height:10))
        return try ToolImage.finish(ctx,name:"Fixture")
    }

    func testTopLeftPixelCoordinatesRedactionCropAndStitch() throws {
        let a = try sample()
        XCTAssertEqual(try a.hex(x:2,y:2), "#FF0000")
        XCTAssertEqual(try a.hex(x:2,y:42), "#FFFFFF")
        let cut = try a.marked(.crop, from: .zero,to: CGPoint(x:10,y:10))
        XCTAssertEqual(cut.width, 10)
        XCTAssertEqual(try cut.hex(x:2,y:2), "#FF0000")
        let redacted = try a.marked(.cover,from: .zero,to: CGPoint(x:12,y:10))
        let diff = try PixelDiff.compare(a,redacted,tolerance:0)
        XCTAssertEqual(diff.changed,120)
        XCTAssertEqual(diff.bounds, CGRect(x:0,y:0,width:12,height:10))
        let stitched = try a.appending(a,overlap:4)
        XCTAssertEqual(stitched.height,96)
        XCTAssertEqual(try stitched.hex(x:2,y:50), "#FF0000")
        XCTAssertThrowsError(try a.appending(cut,overlap:0))
        XCTAssertThrowsError(try a.appending(a,overlap:50))
        XCTAssertThrowsError(try ToolImage.check(100000,100000))
    }
    func testScrollAlignmentAndMultiSegmentReconstruction() throws {
        let ctx = try ToolImage.bitmap(180,360)
        ctx.setFillColor(CGColor(gray:1,alpha:1))
        ctx.fill(CGRect(x:0,y:0,width:180,height:360))
        let blank = try ToolImage.finish(ctx,name:"blank")
        XCTAssertNil(try blank.matchingOverlap(blank))
        for y in 0..<360 {
            ctx.setFillColor(CGColor(srgbRed:CGFloat(y*67%251)/255,green:CGFloat(y*23%239)/255,blue:0,alpha:1))
            ctx.fill(CGRect(x:45,y:y,width:80,height:1))
        }
        let page = try ToolImage.finish(ctx,name:"long")
        func segment(_ y: Int) throws -> ToolImage {
            try page.marked(.crop,from:CGPoint(x:0,y:y),to:CGPoint(x:180,y:y+160))
        }
        var merged = try segment(0)
        XCTAssertNil(try merged.matchingOverlap(merged))
        for y in [100,200] {
            let next = try segment(y)
            let overlap = try XCTUnwrap(merged.matchingOverlap(next))
            XCTAssertEqual(overlap,60)
            merged = try merged.appending(next,overlap:overlap)
        }
        XCTAssertEqual(try PixelDiff.compare(page,merged,tolerance:0).changed,0)
    }

    func testComparisonToleranceAndUncoveredAreas() throws {
        let a = try sample(), b = try sample(60,70)
        XCTAssertEqual(try PixelDiff.compare(a,a,tolerance:0).changed,0)
        let diff = try PixelDiff.compare(a,b,tolerance:255)
        XCTAssertEqual(diff.changed,20*50+60*20)
        XCTAssertEqual(diff.compared,80*50+60*20)
        XCTAssertEqual(try PixelDiff.compare(a,ToolImage.load(a.encoded(),name:"roundtrip"),tolerance:0).changed,0)
    }
    func testImageExportAndResize() throws {
        let a = try sample()
        let jpeg = try ToolImage.load(a.encoded(jpeg:true,longest:40),name:"small")
        XCTAssertEqual(jpeg.size,CGSize(width:40,height:25))
        let png = try ToolImage.load(a.encoded(longest:160),name:"big")
        XCTAssertEqual(png.size,a.size)
    }
    func testVisionReadsLocallyRenderedText() throws {
        let ctx = try ToolImage.bitmap(840,170)
        ctx.setFillColor(CGColor(gray:1,alpha:1))
        ctx.fill(CGRect(x:0,y:0,width:840,height:170))
        let attributes: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:58,weight:.medium),.foregroundColor:NSColor.black]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string:"Happy Launcher 2026",attributes:attributes))
        ctx.textPosition = CGPoint(x:36,y:58)
        CTLineDraw(line,ctx)
        let text = try ToolImage.finish(ctx,name:"OCR").recognize()
        XCTAssertTrue(text.contains("Launcher"),text)
        XCTAssertTrue(text.contains("2026"),text)
    }
    func testTextLinesCodecsAndTables() throws {
        XCTAssertEqual(try TextRule().process("1\r\n2\r\n1\r\n"),"1\r\n2\r\n")
        XCTAssertEqual(try TextRule(operation:.sort).process("a13\na2"),"a2\na13")
        XCTAssertEqual(try TextRule(operation:.trim).process(" a \n  b  "),"a\nb")
        XCTAssertEqual(try TextRule(operation:.clean).process("a\n \nb\n"),"a\nb\n")
        let source = "中文 + 🌙 /=%"
        for (enc,dec) in [(TextOperation.encode64,TextOperation.decode64),(.encodeURL,.decodeURL)] {
            XCTAssertEqual(try TextRule(operation:dec).process(TextRule(operation:enc).process(source)),source)
        }
        XCTAssertThrowsError(try TextRule(operation:.decode64).process("!..."))
        let markdown = try TextRule(operation:.csv).process("名称,值\r\n\"a,b\",\"c\"\"d|e\"\r\n")
        XCTAssertTrue(markdown.contains("a,b | c\"d\\|e"))
        XCTAssertThrowsError(try TextRule(operation:.csv).process("x,y\n1"))
    }
    func testTableCompareUsesCellsAndQuotedRecords() throws {
        let csv = TextRule(operation:.csvCompare,other:"name,price\n\"A,B\",9\n")
        let report = try csv.process("name,price\r\n\"A,B\",5\r\n")
        XCTAssertEqual(report,"第 2 行 · 第 2 列\n− 5\n+ 9")
        XCTAssertEqual(try csv.process("name,price\r\n\"A,B\",9"),"内容一致")
        let tsv = TextRule(operation:.tsvCompare,other:"a\tb\n1\t2\n3\t4")
        XCTAssertTrue(try tsv.process("a\tb\n1\t2").contains("第 3 行 · 第 2 列"))
        XCTAssertThrowsError(try csv.process("a,b\n1\n"))
    }

    func testTextJSONAndRegex() throws {
        XCTAssertEqual(try TextRule(operation:.compact).process("{ \"a\":1, \"a\":2 }"),"{\"a\":1,\"a\":2}")
        XCTAssertEqual(try TextRule(operation:.jsonCompare,other:"{\"a\":1}").process("{ \"a\": 1 }"),"内容一致")
        XCTAssertThrowsError(try TextRule(operation:.format).process("bad"))
        XCTAssertEqual(try TextRule(operation:.regex,pattern:"a([0-9]+)",replacement:"b$1").process("a23 a17"),"b23 b17")
        XCTAssertEqual(try TextRule(operation:.replace,pattern:"..",replacement:"$1").process("A..B"),"A$1B")
        XCTAssertThrowsError(try TextRule(operation:.regex,pattern:"[").process("a"))
    }

    func testBatchValidationAndNameCollision() throws {
        let root = try temp()
        let files = ["test1.txt","test2.txt"].map { root.appendingPathComponent($0) }
        for url in files { try Data("test".utf8).write(to:url) }
        var rule = BatchOptions()
        rule.regex=true; rule.find="[12]"; rule.replace="same"
        XCTAssertTrue(try BatchEngine.plan(files,options:rule).allSatisfy(\.blocked))
        rule.prefix="../"
        XCTAssertTrue(try BatchEngine.plan(files,options:rule).allSatisfy(\.blocked))
        rule = BatchOptions();rule.prefix="UI_";rule.numbering=true
        let plan = try BatchEngine.plan(files,options:rule)
        XCTAssertEqual(plan[0].output?.lastPathComponent,"UI_001_test1.txt")
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath:$0.path) })
        rule.mode = .duplicates
        let rows = try BatchEngine.plan(files,options:rule)
        XCTAssertTrue(rows[1].detail.hasPrefix("重复 ·"))
    }

    func testBatchNeverOverwritesAndRejectsStalePreview() async throws {
        let root = try temp(), source = root.appendingPathComponent("one.txt")
        try Data("one".utf8).write(to:source)
        var rules = BatchOptions(); rules.prefix="new-"
        let item = try XCTUnwrap(BatchEngine.plan([source],options:rules).first)
        let url = try XCTUnwrap(item.output)
        try Data("keep".utf8).write(to:url)
        do { _ = try await BatchEngine.execute(item,options:rules); XCTFail("overwrite") } catch {}
        XCTAssertEqual(try String(contentsOf:url,encoding:.utf8),"keep")
        try FileManager.default.removeItem(at:url)
        try Data("changed".utf8).write(to:source)
        do { _ = try await BatchEngine.execute(item,options:rules); XCTFail("stale") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath:url.path))
        let fresh = try XCTUnwrap(BatchEngine.plan([source],options:rules).first)
        let result = try await BatchEngine.execute(fresh,options:rules)
        try XCTUnwrap(result).validate()
        XCTAssertEqual(try String(contentsOf:url,encoding:.utf8),"changed")
    }

    func testBatchTransformsPDFAndZIP() async throws {
        let root = try temp(), source = root.appendingPathComponent("a.txt")
        try Data("b\nb\na\n".utf8).write(to:source)
        var options = BatchOptions()
        options.mode = .text
        let item = try XCTUnwrap(BatchEngine.plan([source],options:options).first)
        _ = try await BatchEngine.execute(item,options:options)
        XCTAssertEqual(try String(contentsOf:XCTUnwrap(item.output),encoding:.utf8),"b\na\n")
        XCTAssertEqual(try String(contentsOf:source,encoding:.utf8),"b\nb\na\n")
        for mode in [BatchMode.zip,.manifest] {
            options.mode=mode
            let row = try XCTUnwrap(BatchEngine.plan([source],options:options).first)
            _ = try await BatchEngine.execute(row,options:options)
            XCTAssertGreaterThan(try Data(contentsOf:XCTUnwrap(row.output)).count,0)
        }
        let page1 = root.appendingPathComponent("one.pdf"),page2 = root.appendingPathComponent("two.pdf")
        for file in [page1,page2] {
            let doc = PDFDocument(); doc.insert(PDFPage(),at:0)
            XCTAssertTrue(doc.write(to:file))
        }
        options.mode = .merge
        let merge = try XCTUnwrap(BatchEngine.plan([page1,page2],options:options).first)
        _ = try await BatchEngine.execute(merge,options:options)
        let combined = try XCTUnwrap(merge.output)
        XCTAssertEqual(PDFDocument(url:combined)?.pageCount,2)
        options.mode = .split
        let split = try BatchEngine.plan([combined],options:options)
        XCTAssertEqual(split.count,2)
        for row in split {
            _ = try await BatchEngine.execute(row,options:options)
            XCTAssertEqual(PDFDocument(url:try XCTUnwrap(row.output))?.pageCount,1)
        }
    }

    @MainActor func testCaptureHotKeyConflicts() throws {
        let domain="shot-"+UUID().uuidString
        let prefs=try XCTUnwrap(UserDefaults(suiteName:domain))
        defer { prefs.removePersistentDomain(forName:domain) }
        let keys=GlobalHotKey(defaults:prefs)
        defer {keys.stop()}
        XCTAssertEqual(DictationShortcut.startupChoice(in:prefs,shot:true),.controlOptionA)
        let binding = try XCTUnwrap(DictationShortcut.capture(keyCode:UInt16(kVK_ANSI_F),flags:[.control,.command,.shift,.option]))
        keys.registerShot(binding)
        XCTAssertTrue(keys.shotError.isEmpty)
        keys.registerSearch(binding);keys.registerDictation(binding)
        XCTAssertFalse(keys.searchError.isEmpty);XCTAssertFalse(keys.dictationError.isEmpty)
        keys.registerShot(.disabled)
        XCTAssertEqual(DictationShortcut.startupChoice(in:prefs,shot:true),.disabled)
    }
}
