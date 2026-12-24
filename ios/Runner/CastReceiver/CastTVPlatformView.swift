//
//  CastTVPlatformView.swift
//  Runner
//
//  Flutter PlatformView that hosts the virtual TV screen: an AVPlayerLayer
//  framed like a television set with state / position / volume overlays.
//
//  Lifecycle is owned by Flutter: each `UiKitView` creates one platform view;
//  dispose detaches the player and unregisters it from the bridge so no
//  orphan player or port survives the host page.
//

import Flutter
import UIKit
import AVFoundation

final class CastTVViewFactory: NSObject, FlutterPlatformViewFactory {
    private let bridge: CastReceiverBridge

    init(bridge: CastReceiverBridge) {
        self.bridge = bridge
        super.init()
    }

    func create(withFrame frame: CGRect,
                viewIdentifier viewId: Int64,
                arguments args: Any?) -> FlutterPlatformView {
        CastTVPlatformView(frame: frame, bridge: bridge)
    }
}

final class CastTVPlatformView: NSObject, FlutterPlatformView {
    private let screen: CastTVScreen
    private weak var bridge: CastReceiverBridge?

    init(frame: CGRect, bridge: CastReceiverBridge) {
        self.screen = CastTVScreen(frame: frame)
        self.bridge = bridge
        super.init()
        bridge.addView(self)
    }

    func view() -> UIView { screen }

    func dispose() {
        bridge?.removeView(self)
        screen.setPlayer(nil)
    }
}

extension CastTVPlatformView: CastPlayerSurface {
    /// Binds the running engine's player (nil when stopped / disposed).
    func castAttach(player: AVPlayer?) {
        screen.setPlayer(player)
    }

    func castApply(running: Bool, snapshot: CastMediaSnapshot) {
        screen.update(running: running, snapshot: snapshot)
    }

    func castLayerHealth() -> (ready: Bool, width: Double, height: Double) {
        screen.layerHealth()
    }
}

/// The "television": dark bezel, video surface, idle placeholder and the
/// status / progress / volume overlay bars.
final class CastTVScreen: UIView {
    private let bezel = UIView()
    private let videoContainer = UIView()
    private let playerLayer = AVPlayerLayer()

    private let topGradient = CAGradientLayer()
    private let bottomGradient = CAGradientLayer()
    private let nameLabel = UILabel()
    private let badgeLabel = UILabel()
    private let positionLabel = UILabel()
    private let durationLabel = UILabel()
    private let volumeView = UIImageView()
    private let volumeLabel = UILabel()
    private let progressTrack = UIView()
    private let progressFill = UIView()

    private let idleView = UIView()
    private let idleIcon = UIImageView()
    private let idleLabel = UILabel()

    private var progressFraction: Double = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        backgroundColor = .clear

        bezel.translatesAutoresizingMaskIntoConstraints = false
        bezel.backgroundColor = UIColor(white: 0.04, alpha: 1)
        bezel.layer.cornerRadius = 18
        bezel.layer.borderWidth = 2
        bezel.layer.borderColor = UIColor(white: 0.18, alpha: 1).cgColor
        bezel.clipsToBounds = true
        addSubview(bezel)

        videoContainer.translatesAutoresizingMaskIntoConstraints = false
        videoContainer.backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
        videoContainer.layer.addSublayer(playerLayer)
        bezel.addSubview(videoContainer)

        topGradient.colors = [UIColor.black.withAlphaComponent(0.55).cgColor,
                              UIColor.clear.cgColor]
        bottomGradient.colors = [UIColor.clear.cgColor,
                                 UIColor.black.withAlphaComponent(0.6).cgColor]
        bezel.layer.addSublayer(topGradient)
        bezel.layer.addSublayer(bottomGradient)

        nameLabel.text = "红果鉴虚拟电视"
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .white
        badgeLabel.font = .systemFont(ofSize: 11, weight: .medium)
        badgeLabel.textAlignment = .center
        badgeLabel.layer.cornerRadius = 8
        badgeLabel.layer.masksToBounds = true

        let topRow = UIStackView(arrangedSubviews: [nameLabel, UIView(), badgeLabel])
        topRow.translatesAutoresizingMaskIntoConstraints = false
        bezel.addSubview(topRow)

        positionLabel.text = Self.time(0)
        durationLabel.text = Self.time(0)
        for label in [positionLabel, durationLabel, volumeLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            label.textColor = UIColor(white: 0.92, alpha: 1)
        }
        volumeView.tintColor = .white
        volumeView.contentMode = .scaleAspectFit
        volumeLabel.text = "100"

        progressTrack.translatesAutoresizingMaskIntoConstraints = false
        progressTrack.backgroundColor = UIColor(white: 1, alpha: 0.25)
        progressTrack.layer.cornerRadius = 2
        progressFill.backgroundColor = UIColor(red: 0.95, green: 0.32, blue: 0.31, alpha: 1)
        progressTrack.addSubview(progressFill)

        let volumeRow = UIStackView(arrangedSubviews: [volumeView, volumeLabel])
        volumeRow.axis = .horizontal
        volumeRow.spacing = 4
        volumeRow.alignment = .center

        let bottomRow = UIStackView(arrangedSubviews: [
            positionLabel, progressTrack, durationLabel, volumeRow,
        ])
        bottomRow.translatesAutoresizingMaskIntoConstraints = false
        bottomRow.spacing = 8
        bottomRow.alignment = .center
        bezel.addSubview(bottomRow)

        idleView.translatesAutoresizingMaskIntoConstraints = false
        bezel.addSubview(idleView)
        idleIcon.image = UIImage(systemName: "tv")?
            .withConfiguration(UIImage.SymbolConfiguration(pointSize: 44, weight: .regular))
        idleIcon.tintColor = UIColor(white: 0.7, alpha: 1)
        idleLabel.text = "等待投屏连接…"
        idleLabel.font = .systemFont(ofSize: 14, weight: .medium)
        idleLabel.textColor = UIColor(white: 0.75, alpha: 1)
        let idleStack = UIStackView(arrangedSubviews: [idleIcon, idleLabel])
        idleStack.translatesAutoresizingMaskIntoConstraints = false
        idleStack.axis = .vertical
        idleStack.spacing = 12
        idleStack.alignment = .center
        idleView.addSubview(idleStack)

        NSLayoutConstraint.activate([
            bezel.leadingAnchor.constraint(equalTo: leadingAnchor),
            bezel.trailingAnchor.constraint(equalTo: trailingAnchor),
            bezel.topAnchor.constraint(equalTo: topAnchor),
            bezel.bottomAnchor.constraint(equalTo: bottomAnchor),

            videoContainer.leadingAnchor.constraint(equalTo: bezel.leadingAnchor),
            videoContainer.trailingAnchor.constraint(equalTo: bezel.trailingAnchor),
            videoContainer.topAnchor.constraint(equalTo: bezel.topAnchor),
            videoContainer.bottomAnchor.constraint(equalTo: bezel.bottomAnchor),

            topRow.leadingAnchor.constraint(equalTo: bezel.leadingAnchor, constant: 12),
            topRow.trailingAnchor.constraint(equalTo: bezel.trailingAnchor, constant: -12),
            topRow.topAnchor.constraint(equalTo: bezel.topAnchor, constant: 10),
            badgeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 46),
            badgeLabel.heightAnchor.constraint(equalToConstant: 18),

            bottomRow.leadingAnchor.constraint(equalTo: bezel.leadingAnchor, constant: 12),
            bottomRow.trailingAnchor.constraint(equalTo: bezel.trailingAnchor, constant: -12),
            bottomRow.bottomAnchor.constraint(equalTo: bezel.bottomAnchor, constant: -10),
            progressTrack.heightAnchor.constraint(equalToConstant: 4),
            progressTrack.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            volumeView.widthAnchor.constraint(equalToConstant: 16),
            volumeView.heightAnchor.constraint(equalToConstant: 16),

            idleView.centerXAnchor.constraint(equalTo: bezel.centerXAnchor),
            idleView.centerYAnchor.constraint(equalTo: bezel.centerYAnchor),
            idleStack.centerXAnchor.constraint(equalTo: idleView.centerXAnchor),
            idleStack.centerYAnchor.constraint(equalTo: idleView.centerYAnchor),
        ])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = videoContainer.bounds
        let gradientHeight: CGFloat = 56
        topGradient.frame = CGRect(x: 0, y: 0,
                                   width: bezel.bounds.width, height: gradientHeight)
        bottomGradient.frame = CGRect(x: 0,
                                      y: max(0, bezel.bounds.height - gradientHeight),
                                      width: bezel.bounds.width, height: gradientHeight)
        let width = progressTrack.bounds.width * CGFloat(progressFraction)
        progressFill.frame = CGRect(x: 0, y: 0,
                                    width: width,
                                    height: progressTrack.bounds.height)
        progressFill.layer.cornerRadius = 2
    }

    func setPlayer(_ player: AVPlayer?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.player = player
        CATransaction.commit()
        // Late-mounted views may already have a non-zero frame: sync the layer
        // immediately instead of waiting for the next layout pass (black frame
        // guard). Zero-bounds views are fixed by layoutSubviews once laid out.
        if videoContainer.bounds != .zero {
            playerLayer.frame = videoContainer.bounds
        }
        setNeedsLayout()
    }

    /// Render-layer diagnostic for the playback-health channel.
    func layerHealth() -> (ready: Bool, width: Double, height: Double) {
        (playerLayer.isReadyForDisplay,
         Double(playerLayer.bounds.width),
         Double(playerLayer.bounds.height))
    }

    func update(running: Bool, snapshot: CastMediaSnapshot) {
        let presentation: (text: String, color: UIColor)
        if !running {
            presentation = ("已关闭", UIColor(white: 0.5, alpha: 1))
        } else {
            switch snapshot.state {
            case .playing:
                presentation = ("播放中", UIColor(red: 0.20, green: 0.65, blue: 0.35, alpha: 1))
            case .paused:
                presentation = ("已暂停", UIColor(red: 0.93, green: 0.62, blue: 0.18, alpha: 1))
            case .stopped:
                presentation = ("已停止", UIColor(white: 0.45, alpha: 1))
            case .transitioning:
                presentation = ("加载中", UIColor(red: 0.25, green: 0.55, blue: 0.95, alpha: 1))
            case .noMediaPresent:
                presentation = ("待机", UIColor(white: 0.45, alpha: 1))
            }
        }
        badgeLabel.text = "  \(presentation.text)  "
        badgeLabel.textColor = .white
        badgeLabel.backgroundColor = presentation.color

        let hasMedia = running && snapshot.mediaURL != nil
        idleView.isHidden = hasMedia

        positionLabel.text = Self.time(snapshot.position)
        durationLabel.text = Self.time(snapshot.duration)
        progressFraction = snapshot.duration > 0
            ? min(max(snapshot.position / snapshot.duration, 0), 1)
            : 0

        volumeLabel.text = "\(snapshot.volume)"
        let iconName = snapshot.muted
            ? "speaker.slash.fill"
            : (snapshot.volume == 0 ? "speaker.fill"
               : (snapshot.volume < 50 ? "speaker.wave.1.fill" : "speaker.wave.2.fill"))
        volumeView.image = UIImage(systemName: iconName)

        setNeedsLayout()
    }

    private static func time(_ seconds: Double) -> String {
        CastRelTime.format(seconds: seconds.isFinite ? seconds : 0)
    }
}
