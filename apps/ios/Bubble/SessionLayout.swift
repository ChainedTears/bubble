import SwiftUI

/// Places the remote screen and the trackpad for whatever space there is.
/// Flat, the whole screen is both. Half folded, the picture stands up on one
/// side of the hinge and the trackpad lies on the other, like a laptop.
struct SessionLayout<Screen: View, Pad: View>: View {
    /// The size is the picture's own area, which is what the host is asked to match.
    @ViewBuilder var screen: (CGSize) -> Screen
    @ViewBuilder var pad: (_ separate: Bool) -> Pad

    var body: some View {
        GeometryReader { geo in
            let all = CGRect(origin: .zero, size: geo.size)
            if let fold = fold(geo), fold.width > fold.height {
                let top = CGRect(x: 0, y: 0, width: all.width, height: fold.minY)
                let bottom = CGRect(x: 0, y: fold.maxY, width: all.width, height: all.height - fold.maxY)
                screen(top.size).frame(width: top.width, height: top.height)
                pad(true).frame(width: bottom.width, height: bottom.height).offset(y: bottom.minY)
            } else {
                screen(all.size)
                pad(false)
            }
        }
    }

    private func fold(_ geo: GeometryProxy) -> CGRect? {
        guard #available(iOS 27.1, *) else { return nil }
        return geo.reservedRegions(kind: .division).first { $0.isActive }?.frame
    }
}
