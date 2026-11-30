import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

enum EmailReaderRenderingConfiguration {
    static var enablesPreparedHTMLWarmup: Bool {
        true
    }

    static var enablesOffscreenWebViewAdoption: Bool {
        FullEmailWebViewAdoptionPolicy.allowsPrerenderedWebViewAdoption
    }
}
