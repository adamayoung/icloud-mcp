import Crypto
import Foundation
public import JSONKit

/// The hash that ties a confirm token to one tool, its arguments and the preview, whatever order the
/// client sent the keys in. The TypeScript server makes the same one.
public func bindingHash(_ value: JSON) -> String {
    Data(SHA256.hash(data: Data(value.canonicalText.utf8))).base64EncodedString()
        .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
}
