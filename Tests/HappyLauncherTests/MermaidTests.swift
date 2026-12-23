import XCTest
@testable import HappyLauncher

final class MermaidTests: XCTestCase {
    @MainActor func testOfflineRendererRecoversAfterInvalidDiagram() async throws {
        let renderer = MermaidRenderer()
        let gantt = "gantt\n dateFormat YYYY-MM-DD\n Task :a1, 2026-12-01, 8d"
        let initialSize = try await renderer.render(gantt).size
        let flow = try await renderer.render("flowchart LR\n A[开始] --> B[结束]")
        XCTAssertGreaterThan(flow.size.width, 100)
        do {
            _ = try await renderer.render("flowchart TD\n A[")
            XCTFail("Invalid diagram should report an error")
        } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
        let sequence = try await renderer.render("sequenceDiagram\n Alice->>Bob: Hello")
        XCTAssertGreaterThan(sequence.size.height, 80)
        let repeatedSize = try await renderer.render(gantt).size
        XCTAssertEqual(repeatedSize, initialSize)
    }

    func testMarkdownInterleavesDiagramsAndRegularCode() {
        let source = """
        # 计划
        ```mermaid
        flowchart LR
          A[第一步] --> B[完成]
        ```

        ```json
        {"name":"mermaid"}
        ```
        ~~~Mermaid
        sequenceDiagram
          A->>B: 确认
        ~~~
        结束
        """
        let blocks = MarkdownPreview.parse(source)
        XCTAssertEqual(blocks.count, 5)
        guard blocks.count == 5, case .text(let title) = blocks[0],
              case .text(let code) = blocks[2], case .text(let footer) = blocks[4] else {
            return XCTFail("Expected Markdown before, between and after diagrams")
        }
        XCTAssertEqual(String(title.characters), "计划")
        XCTAssertEqual(blocks[1], .mermaid("flowchart LR\n  A[第一步] --> B[完成]\n"))
        XCTAssertEqual(String(code.characters), "{\"name\":\"mermaid\"}\n")
        XCTAssertEqual(blocks[3], .mermaid("sequenceDiagram\n  A->>B: 确认\n"))
        XCTAssertEqual(String(footer.characters), "结束")
    }

    func testQuotedFenceExampleStaysLiteral() {
        let source = "示例：`mermaid`\n\n````markdown\n```mermaid\ngraph TD\n A-->B\n```\n````"
        let blocks = MarkdownPreview.parse(source)
        XCTAssertEqual(blocks.count, 1)
        guard case .text(let body) = blocks.first else { return XCTFail("Example must stay literal") }
        XCTAssertTrue(String(body.characters).contains("```mermaid"))
    }
}
