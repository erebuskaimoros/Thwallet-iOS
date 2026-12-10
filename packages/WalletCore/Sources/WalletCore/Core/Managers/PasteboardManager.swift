
import UIKit

class PasteboardManager {
    var value: String? {
        UIPasteboard.general.string
    }

    func set(value: String) {
        UIPasteboard.general.string = value
    }
}

enum CopyHelper {
    static func copy(value: String, expiration: TimeInterval?) {
        if let expiration {
            UIPasteboard.general.setItems(
                [["public.utf8-plain-text": value]],
                options: [.expirationDate: Date().addingTimeInterval(expiration)]
            )
        } else {
            UIPasteboard.general.string = value
        }
    }

    static func copyAndNotify(value: String, expiration: TimeInterval? = nil) {
        copy(value: value, expiration: expiration)
        HudHelper.instance.show(banner: .copied)
    }
}
