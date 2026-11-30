import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

enum FullEmailOpenPayloadReuseDecision: Equatable {
    case reusable
    case missingCurrentHTMLSource
    case staleSource(currentSourceSignature: String)
    case wrapperInputsMismatch
}
