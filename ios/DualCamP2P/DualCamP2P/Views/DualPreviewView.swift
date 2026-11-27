import AVFoundation
import SwiftUI

final class PreviewLayerContainerView: UIView {
    let previewLayer = AVCaptureVideoPreviewLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        previewLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(previewLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer.frame = bounds
    }
}

struct DualPreviewView: UIViewRepresentable {
    @ObservedObject var captureManager: MultiCamCaptureManager
    let swapFrontAndBack: Bool

    final class Coordinator {
        let backView = PreviewLayerContainerView()
        let frontView = PreviewLayerContainerView()
        var normalConstraints: [NSLayoutConstraint] = []
        var swappedConstraints: [NSLayoutConstraint] = []
        var attached = false
        var lastSwapState: Bool?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        container.clipsToBounds = true

        let coord = context.coordinator
        let backView = coord.backView
        let frontView = coord.frontView

        backView.translatesAutoresizingMaskIntoConstraints = false
        frontView.translatesAutoresizingMaskIntoConstraints = false
        backView.clipsToBounds = true
        frontView.clipsToBounds = true

        container.addSubview(backView)
        container.addSubview(frontView)

        coord.normalConstraints = [
            backView.topAnchor.constraint(equalTo: container.topAnchor),
            backView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            backView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            backView.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            frontView.widthAnchor.constraint(equalToConstant: 108),
            frontView.heightAnchor.constraint(equalToConstant: 162),
            frontView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            frontView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12)
        ]

        coord.swappedConstraints = [
            frontView.topAnchor.constraint(equalTo: container.topAnchor),
            frontView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            frontView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            frontView.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            backView.widthAnchor.constraint(equalToConstant: 108),
            backView.heightAnchor.constraint(equalToConstant: 162),
            backView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            backView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12)
        ]

        applyLayout(container: container, coord: coord, swapped: swapFrontAndBack)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let coord = context.coordinator
        if captureManager.isRunning, !captureManager.isUsingSyntheticFallback, !coord.attached {
            captureManager.attachPreviewLayers(
                backLayer: coord.backView.previewLayer,
                frontLayer: coord.frontView.previewLayer
            )
            coord.attached = true
        }

        if coord.lastSwapState != swapFrontAndBack {
            applyLayout(container: uiView, coord: coord, swapped: swapFrontAndBack)
        }
    }

    private func applyLayout(container: UIView, coord: Coordinator, swapped: Bool) {
        coord.lastSwapState = swapped

        if swapped {
            NSLayoutConstraint.deactivate(coord.normalConstraints)
            NSLayoutConstraint.activate(coord.swappedConstraints)
            styleAsMain(coord.frontView)
            styleAsPip(coord.backView)
            container.bringSubviewToFront(coord.backView)
        } else {
            NSLayoutConstraint.deactivate(coord.swappedConstraints)
            NSLayoutConstraint.activate(coord.normalConstraints)
            styleAsMain(coord.backView)
            styleAsPip(coord.frontView)
            container.bringSubviewToFront(coord.frontView)
        }
        container.layoutIfNeeded()
    }

    private func styleAsMain(_ view: UIView) {
        view.layer.cornerRadius = 0
        view.layer.borderWidth = 0
        view.layer.borderColor = nil
    }

    private func styleAsPip(_ view: UIView) {
        view.layer.cornerRadius = 14
        view.layer.borderWidth = 1.5
        view.layer.borderColor = UIColor.systemGreen.withAlphaComponent(0.85).cgColor
    }
}
