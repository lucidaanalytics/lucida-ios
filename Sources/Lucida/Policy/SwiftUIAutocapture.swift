#if canImport(SwiftUI)
import SwiftUI

public extension View {
    /// Names this view in `$autocapture` taps (SwiftUI draws without UIKit views, so there is no label to read otherwise).
    func lucidaLabel(_ label: String) -> some View { background(LucidaTagMarker(role: .label(label))) }

    /// Taps on this view (and anything inside it) are never autocaptured.
    func lucidaNoCapture() -> some View { background(LucidaTagMarker(role: .noCapture)) }

    /// Taps here still send `$autocapture` but never count toward `$rageclick` (steppers, counters, games).
    func lucidaNoRageTap() -> some View { background(LucidaTagMarker(role: .noRageTap)) }
}

#if canImport(UIKit) && !os(watchOS)
import UIKit

/// Invisible UIKit view behind the tagged SwiftUI content; `UIKitAutocaptureTap` reads it when a tap lands in a hosting view.
final class LucidaTagView: UIView {
    var role: SwiftUITagRole = .noCapture
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        backgroundColor = .clear
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

private struct LucidaTagMarker: UIViewRepresentable {
    let role: SwiftUITagRole
    func makeUIView(context: Context) -> LucidaTagView {
        let v = LucidaTagView()
        v.role = role
        return v
    }
    func updateUIView(_ v: LucidaTagView, context: Context) { v.role = role }
}

enum SwiftUIAutocapture {
    /// The nearest SwiftUI hosting view at or above `view` (SwiftUI content is opaque to the UIKit chain).
    static func hostingView(_ view: UIView) -> UIView? {
        var cur: UIView? = view
        while let v = cur {
            if String(describing: type(of: v)).contains("HostingView") { return v }
            cur = v.superview
        }
        return nil
    }

    /// Every visible tag marker under `host`, framed in `window` points.
    static func tags(in host: UIView, window: UIWindow) -> [SwiftUITag] {
        var out: [SwiftUITag] = []
        func walk(_ v: UIView, depth: Int) {
            if let t = v as? LucidaTagView, !t.isHidden {
                let f = t.convert(t.bounds, to: window)
                out.append(SwiftUITag(role: t.role, x: f.minX, y: f.minY, width: f.width, height: f.height))
            }
            guard depth < 60 else { return }
            for s in v.subviews { walk(s, depth: depth + 1) }
        }
        walk(host, depth: 0)
        return out
    }
}
#else
private struct LucidaTagMarker: View {
    let role: SwiftUITagRole
    var body: some View { Color.clear }  // no UIKit tree to read on this platform
}
#endif
#endif
