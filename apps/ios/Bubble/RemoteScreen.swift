import AVFoundation
import BubbleKit
import SwiftUI
import UIKit

/// The remote picture with the pointer drawn on top. The pointer is a layer
/// moved directly, so it keeps up with the finger whatever the network does.
final class RemoteScreen: UIView {
    private let video = AVSampleBufferDisplayLayer()
    private let arrow = CALayer()
    let sink: FrameSink
    /// The remote desktop, in its own points.
    var desktop = CGSize.zero { didSet { if desktop != oldValue { setNeedsLayout() } } }
    private(set) var pointer = CGPoint.zero
    private var last: CursorUpdate?
    private var arrowSize = CGSize(width: 15, height: 22), hotSpot = CGPoint.zero
    private var picture = CGRect.zero
    private var keyboard: CGFloat = 0
    /// False while only a real keyboard is in use; stale sizes are ignored then.
    var makesRoomForKeyboard = false { didSet { if !makesRoomForKeyboard { keyboard = 0; place() } } }

    var pointsPerDesktopPoint: CGFloat { desktop.width > 0 ? picture.width / desktop.width : 0 }

    init() {
        sink = FrameSink(video.sampleBufferRenderer)
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        video.videoGravity = .resize
        video.preventsDisplaySleepDuringVideoPlayback = true
        layer.addSublayer(video)
        arrow.isHidden = true
        arrow.contentsGravity = .resize
        arrow.contents = Self.plainArrow.cgImage
        layer.addSublayer(arrow)
        clipsToBounds = true
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard desktop.width > 0 else { return }
        picture = AVMakeRect(aspectRatio: desktop, insideRect: bounds)
        still { video.frame = picture }
        place()
    }

    func confirmed(_ c: CursorUpdate, _ t: PointerTotals) { last = c; moved(t) }

    func moved(_ t: PointerTotals) {
        guard let last else { return }
        let p = last.predicted(t)
        pointer = CGPoint(x: min(max(p.x, 0), max(desktop.width - 1, 0)), y: min(max(p.y, 0), max(desktop.height - 1, 0)))
        arrow.isHidden = !last.visible
        place()
    }

    func setCursor(_ image: UIImage?, size: CGSize, hotSpot h: CGPoint) {
        guard let image, size.width > 0, size.height > 0, size.width < 300, size.height < 300 else { return }
        still { arrow.contents = image.cgImage }
        arrowSize = size; hotSpot = h
        place()
    }

    private func place() {
        let k = pointsPerDesktopPoint
        guard k > 0 else { return }
        let at = CGPoint(x: picture.minX + pointer.x * k, y: picture.minY + pointer.y * k)
        still {
            arrow.frame = CGRect(x: at.x - hotSpot.x * k, y: at.y - hotSpot.y * k, width: arrowSize.width * k, height: arrowSize.height * k)
            // Slides up when the keyboard would cover the pointer.
            let hidden = keyboard > 0 ? max(0, at.y + 70 - (bounds.height - keyboard)) : 0
            layer.sublayerTransform = CATransform3DMakeTranslation(0, -min(hidden, keyboard), 0)
        }
    }

    @objc private func keyboardMoved(_ n: Notification) {
        guard makesRoomForKeyboard, let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, let window else { return }
        let r = convert(window.convert(end, from: window.screen.coordinateSpace), from: window)
        // Anything that isn't at the bottom belongs to the other display.
        keyboard = r.maxY >= bounds.maxY - 1 && r.minY > bounds.minY ? max(0, bounds.maxY - r.minY) : 0
        place()
    }

    private func still(_ f: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        f()
        CATransaction.commit()
    }

    private static let plainArrow = UIGraphicsImageRenderer(size: CGSize(width: 15, height: 22)).image { _ in
        let p = UIBezierPath()
        for (i, (x, y)) in [(1, 1), (1, 17), (5, 13.5), (7.6, 20.5), (10.4, 19.4), (7.7, 12.6), (12.6, 12.4)].enumerated() {
            i == 0 ? p.move(to: CGPoint(x: x, y: y)) : p.addLine(to: CGPoint(x: x, y: y))
        }
        p.close()
        UIColor.white.setFill(); p.fill()
        UIColor.black.setStroke(); p.lineWidth = 1.2; p.lineJoinStyle = .round; p.stroke()
    }
}

struct RemoteScreenView: UIViewRepresentable {
    let screen: RemoteScreen
    func makeUIView(context: Context) -> RemoteScreen { screen }
    func updateUIView(_ v: RemoteScreen, context: Context) {}
}
