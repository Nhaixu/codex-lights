import CoreGraphics
import Foundation

struct PanelPosition: Equatable {
    static let key = "panelPosition"
    let display: String
    let right: CGFloat
    let top: CGFloat

    init(display: String, frame: CGRect, visible: CGRect) {
        self.display = display
        right = max(0, visible.maxX - frame.maxX)
        top = max(0, visible.maxY - frame.maxY)
    }

    init?(stored: [String: Any]?) {
        guard let stored, let display = stored["display"] as? String,
              let right = (stored["right"] as? NSNumber)?.doubleValue,
              let top = (stored["top"] as? NSNumber)?.doubleValue,
              right.isFinite, top.isFinite, right >= 0, top >= 0 else { return nil }
        self.display = display
        self.right = right
        self.top = top
    }

    var stored: [String: Any] { ["display": display, "right": right, "top": top] }

    // Fit the current layout without changing the anchor saved by the user.
    func frame(size: CGSize, in visible: CGRect) -> CGRect {
        let x = max(visible.minX, visible.maxX - right - size.width)
        let y = max(visible.minY, visible.maxY - top - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
}
