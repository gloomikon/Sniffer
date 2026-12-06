import SwiftUI

/// Hook for the main window: opens the Welcome window on first launch and, once onboarding was seen,
/// shows a slim non-blocking banner while the helper needs (re)installing for this build.
/// Use as `.safeAreaInset(edge: .top, spacing: 0) { HelperBanner(model: model, router: router) }`.
struct HelperBanner: View {
    let model: AppModel
    let router: AppRouter
    @Environment(\.openWindow) private var openWindow

    private var visible: Bool {
        router.onboardingSeen && !router.helperBannerDismissed && model.systemProxy.state == .needsInstall
    }

    var body: some View {
        VStack(spacing: 0) {
            if visible {
                banner
            }
        }
        .frame(maxWidth: .infinity)
        // An empty stack still appears, so the first-launch check runs.
        .task(id: model.systemProxy.state == .checking) {
            guard model.systemProxy.state != .checking, !router.onboardingSeen else { return }
            openWindow(id: WindowID.onboarding)
        }
    }

    private var banner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(HelperInstaller.canInstall
                 ? "The system proxy helper needs to be installed for this build of Sniffer."
                 : "The system proxy needs the installed app: run make install, then open /Applications/Sniffer.app.")
                .lineLimit(2)
            Spacer(minLength: 8)
            if HelperInstaller.canInstall {
                Button("Install Helper…") { openWindow(id: WindowID.onboarding) }
                    .controlSize(.small)
            }
            Button {
                router.helperBannerDismissed = true
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Hide until next launch")
            .accessibilityLabel("Dismiss")
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
        .overlay(alignment: .bottom) { Divider() }
    }
}
