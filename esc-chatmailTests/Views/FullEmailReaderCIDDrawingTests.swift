#if os(iOS)
import UIKit
import WebKit
import XCTest
@testable import esc_chatmail

extension FullEmailReaderWebViewTests {
    /// Exercises WebKit's actual resource cache across two documents in the same reader.
    func testReaderReload_standInThenArrival_drawsTheImage() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let png = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 2), format: format).pngData { renderer in
            UIColor.blue.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 4, height: 2))
        }
        let handler = CIDSchemeHandler(message: nil, loadData: { _ in png })
        let view = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 600),
            configuration: FullInteractiveEmailWebView.makeConfiguration(cidHandler: handler)
        )
        let window = try makeTestHostWindow()
        let controller = UIViewController()
        controller.view = view
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }

        let id = "reader-\(UUID().uuidString.lowercased())@example.com"
        func draw(_ phase: Int) async throws -> Int {
            handler.beginLoad()
            view.loadHTMLString(
                "<body data-phase='\(phase)'><img id='target' src='cid:\(id)'></body>",
                baseURL: URL(string: "about:blank")
            )
            let script = """
                (() => {
                    const image = document.getElementById('target');
                    return document.body?.dataset.phase === '\(phase)' && image?.complete
                        ? image.naturalWidth : -1;
                })()
                """
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline {
                if let value = try? await view.evaluateJavaScript(script) as? NSNumber, value.intValue >= 0 {
                    return value.intValue
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("WebKit did not finish the image in document \(phase)")
            return -1
        }

        let initialWidth = try await draw(1)
        XCTAssertEqual(initialWidth, 1)
        XCTAssertTrue(handler.servedContentIDs.isEmpty)
        handler.localResources = [.init(contentID: id, localURL: "synthetic", mimeType: "image/png")]
        let finalWidth = try await draw(2)
        XCTAssertEqual(finalWidth, 4)
        XCTAssertEqual(handler.servedContentIDs, [id])
    }
}
#endif
