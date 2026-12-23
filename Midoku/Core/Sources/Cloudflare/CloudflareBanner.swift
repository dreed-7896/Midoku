import SwiftUI
import UIKit

/// The strip at the top of the screen while a Cloudflare check runs. Tapping it shows the page.
@MainActor
final class CloudflareBanner {
    static let shared = CloudflareBanner()

    enum State: Equatable {
        case checking(host: String)
        case passed(host: String)
        case failed(host: String)
    }

    private var view: (UIView & UIContentView)?
    private var hideTask: Task<Void, Never>?

    private init() {}

    func show(_ state: State, in window: UIWindow, onShow: @escaping () -> Void = {}, onCancel: @escaping () -> Void = {}) {
        hideTask?.cancel()
        let configuration = UIHostingConfiguration {
            CloudflareBannerView(state: state, onShow: onShow, onCancel: onCancel)
        }
        .margins(.all, 0)

        if let view, view.superview === window {
            view.configuration = configuration
            // Sheets presented meanwhile sit above it.
            window.bringSubviewToFront(view)
        } else {
            view?.removeFromSuperview()
            let view = configuration.makeContentView()
            view.backgroundColor = .clear
            view.translatesAutoresizingMaskIntoConstraints = false
            window.addSubview(view)
            let width = view.widthAnchor.constraint(equalTo: window.widthAnchor, constant: -24)
            width.priority = .defaultHigh
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor, constant: 6),
                view.centerXAnchor.constraint(equalTo: window.centerXAnchor),
                view.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
                view.heightAnchor.constraint(equalToConstant: 52),
                width
            ])
            self.view = view
            view.alpha = 0
            view.transform = CGAffineTransform(translationX: 0, y: -70)
            UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                view.alpha = 1
                view.transform = .identity
            }
        }

        switch state {
            case .checking(let host):
                UIAccessibility.post(notification: .announcement, argument: "Checking with Cloudflare for \(host)")
            case .passed: hide(after: 1.4)
            case .failed: hide(after: 3.5)
        }
    }

    func hide(after delay: TimeInterval = 0) {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self, let view = self.view else { return }
            self.view = nil
            UIView.animate(withDuration: 0.25, animations: {
                view.alpha = 0
                view.transform = CGAffineTransform(translationX: 0, y: -70)
            }, completion: { _ in view.removeFromSuperview() })
        }
    }
}

private struct CloudflareBannerView: View {
    let state: CloudflareBanner.State
    let onShow: () -> Void
    let onCancel: () -> Void

    private var content: (title: String, host: String) {
        switch state {
            case .checking(let host): ("Passing Cloudflare check…", host)
            case .passed(let host): ("Cloudflare check passed", host)
            case .failed(let host): ("Cloudflare check not completed", host)
        }
    }

    private var isChecking: Bool {
        if case .checking = state { true } else { false }
    }

    var body: some View {
        HStack(spacing: 12) {
            Group {
                switch state {
                    case .checking: MDLoadingBar(width: 22)
                    case .passed: Image(systemName: "checkmark.shield").foregroundStyle(Color.mdMint)
                    case .failed: Image(systemName: "exclamationmark.shield").foregroundStyle(Color.mdAmber)
                }
            }
            .font(.system(size: 17, weight: .semibold))
            .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(content.title).font(.mdSystem(size: 14, weight: .semibold)).foregroundStyle(Color.mdText)
                Text(content.host).font(.mdSystem(size: 12)).foregroundStyle(Color.mdText3)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            if isChecking {
                Button(action: onShow) {
                    Text("Show").font(.mdSystem(size: 13, weight: .semibold)).foregroundStyle(Color.mdAccent)
                        .padding(.horizontal, 8).frame(height: 44).contentShape(Rectangle())
                }
                Button(action: onCancel) {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.mdText3)
                        .frame(width: 36, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Cancel check")
            }
        }
        .buttonStyle(.plain)
        .padding(.leading, 14)
        .padding(.trailing, isChecking ? 4 : 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.mdS2)
        .overlay(Rectangle().strokeBorder(Color.mdLine2, lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 12, y: 6)
    }
}
