import SwiftUI
import AppKit
import Combine

/// The update UI, laid out from Sparkle 2's own windows (measured by driving
/// Sparkle.framework offscreen): the update offer, an untitled resizable window with the icon
/// and headline, release notes, the automatic-install checkbox and Skip / Remind Me Later /
/// Install Update; then Sparkle's status window ("Checking for updates…", "Downloading
/// update…", "Extracting update…", "Ready to Install") with its progress bar, status line
/// and single button; up to date and errors are standard alerts. Every step is drawn from
/// `AppUpdater.state`, so the window and the menus never disagree.
///
/// The layout and English wording are modeled on Sparkle 2's windows (sparkle-project.org, MIT
/// licensed; see the README). No Sparkle code is included.
@MainActor
final class UpdateWindowController {
    private unowned let updater: AppUpdater

    init(updater: AppUpdater) {
        self.updater = updater
    }

    /// Sparkle names the app by its display name ("Mouse Master").
    private var appName: String { updater.displayName }

    private var window: NSWindow?
    private var stateObservation: AnyCancellable?
    private var showingOffer = false
    private var showingAlert = false

    /// Sparkle's update alert: 573 × 370 content, resizable down to 462 wide.
    private static let offerSize = NSSize(width: 573, height: 370)

    /// Check for Updates… from a menu: starts a check, or joins the one under way, unless an update is
    /// already being installed, then shows the window either way.
    func checkForUpdates() {
        guard !showingAlert else { return NSApp.activate(ignoringOtherApps: true) }
        switch updater.state {
        case .idle, .upToDate, .failed, .checking: updater.startCheck()
        // An offer from days ago may have been overtaken by a newer release. One on screen stays put.
        case .available: if !isVisible { updater.startCheck() }
        case .downloading, .ready, .installing: break
        }
        show(activate: true)
    }

    var isVisible: Bool { window?.isVisible == true }

    /// Says why the last step failed. With the window open, that already happens as the state changes.
    func reportFailure() {
        if !isVisible { presentAlert(for: updater.state) }
    }

    /// The daily check found an update: bring the window up without taking focus
    /// from whatever the user is doing.
    func announce() {
        show(activate: false)
    }

    func close() {
        window?.close()
    }

    private func show(activate: Bool) {
        if window == nil {
            let hosting = NSHostingController(rootView: UpdateView(updater: updater, close: { [weak self] in self?.close() }))
            let window = NSWindow(contentViewController: hosting)
            window.isReleasedWhenClosed = false
            self.window = window
            stateObservation = updater.$state
                .receive(on: RunLoop.main)
                .sink { [weak self] state in self?.stateChanged(to: state) }
            window.center()
        }
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
        } else {
            window?.orderFrontRegardless()
        }
    }

    /// Like Sparkle, the end of a check or a failure is a standard alert rather than a
    /// step of this window: the window closes and the alert takes its place.
    private func stateChanged(to state: AppUpdater.State) {
        switch state {
        case .upToDate, .failed:
            guard let window, window.isVisible else { return }
            window.close()
            presentAlert(for: state)
        default:
            style(for: state)
        }
    }

    /// Shows the alert after this update pass, so it doesn't run inside the publisher's delivery. From the
    /// run loop, not the main queue: a main-queue block holds up that queue, and with it much of the app,
    /// until the alert is dismissed.
    private func presentAlert(for state: AppUpdater.State) {
        guard !showingAlert else { return }
        showingAlert = true
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated { self?.showAlert(for: state) }
        }
    }

    private func showAlert(for state: AppUpdater.State) {
        defer { showingAlert = false }
        let alert = NSAlert()
        switch state {
        case .upToDate:
            alert.messageText = "You’re up to date!"
            alert.informativeText = "\(appName) \(updater.currentVersion) is currently the newest version available."
        case .failed(let message):
            alert.alertStyle = .warning
            alert.messageText = "Update Error!"
            alert.informativeText = message
        default:
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// The offer is Sparkle's update alert: untitled, closable, resizable. Every other step
    /// is its status window: titled, no close button, sized to its content.
    private func style(for state: AppUpdater.State) {
        guard let window else { return }
        if case .available = state {
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.title = "Software Update"
            if !showingOffer { window.setContentSize(Self.offerSize) }
            showingOffer = true
        } else {
            window.styleMask = [.titled]
            window.titleVisibility = .visible
            window.titlebarAppearsTransparent = false
            switch state {
            case .idle, .checking: window.title = "Software Update"
            default: window.title = "Updating \(appName)"
            }
            showingOffer = false
        }
    }
}

private struct UpdateView: View {
    @ObservedObject var updater: AppUpdater
    let close: () -> Void

    private var appName: String { updater.displayName }

    var body: some View {
        Group {
            switch updater.state {
            case .available(let release):
                offer(release)
            default:
                status
            }
        }
        // Sparkle's labels and notes use the full-strength text color, not the
        // slightly dimmed label color SwiftUI's Text defaults to.
        .foregroundStyle(Color(nsColor: .textColor))
    }

    // MARK: Offer (Sparkle's SUUpdateAlert)

    private func offer(_ release: AppUpdater.Release) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                appIcon
                VStack(alignment: .leading, spacing: 8) {
                    Text("A new version of \(appName) is available!")
                        .font(.system(size: 13, weight: .bold))
                    Text("\(appName) \(release.version) is now available—you have \(updater.currentVersion). Would you like to download it now?")
                        .font(.system(size: 11))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 13)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            ReleaseNotesView(markdown: release.notes)
                .padding(.top, 12)

            Toggle("Automatically download and install updates in the future", isOn: $updater.automaticallyInstalls)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .padding(.top, 12)

            HStack(spacing: 12) {
                Button("Skip This Version") {
                    updater.skip(release)
                    close()
                }
                Spacer()
                // Sparkle gives the two right-hand buttons the same width.
                Button(action: close) {
                    Text("Remind Me Later").frame(minWidth: 106)
                }
                .keyboardShortcut(.cancelAction)
                Button {
                    Task { await updater.download(release) }
                } label: {
                    Text("Install Update").frame(minWidth: 106)
                }
                .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            .padding(.top, 8)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .frame(minWidth: 462, maxWidth: .infinity, minHeight: 300, maxHeight: .infinity)
    }

    // MARK: Status (Sparkle's SUStatus window)

    /// 400 × 114: icon at (20, 4); title at x 92, 14 from the top; a 20pt progress bar 8 below it; the
    /// status line and the one button on the bottom row, 20 from the bottom-right corner.
    private var status: some View {
        VStack(alignment: .leading, spacing: -2) {
            HStack(alignment: .top, spacing: 8) {
                appIcon
                VStack(alignment: .leading, spacing: 8) {
                    Text(statusTitle)
                        .font(.system(size: 13, weight: .bold))
                        .frame(height: 16)
                    progressBar
                        .frame(height: 20)
                }
                .padding(.top, 10)
            }
            HStack(spacing: 0) {
                Text(statusLine)
                    .font(.system(size: 13))
                    .monospacedDigit()
                Spacer(minLength: 8)
                statusButton
                    .controlSize(.large)
            }
            .frame(height: 28)
            .padding(.leading, 72)
        }
        .padding(.top, 4)
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .frame(width: 400)
    }

    private var statusTitle: String {
        switch updater.state {
        case .downloading(_, let progress): progress < 1 ? "Downloading update…" : "Extracting update…"
        case .ready: "Ready to Install"
        case .installing: "Installing update…"
        // Up to date and errors end in an alert (see stateChanged), so the window only
        // ever shows them for the instant before it closes.
        case .idle, .checking, .upToDate, .failed, .available: "Checking for updates…"
        }
    }

    @ViewBuilder private var progressBar: some View {
        switch updater.state {
        case .downloading(_, let progress):
            ProgressView(value: progress)
        case .ready:
            ProgressView(value: 1)
        default:
            ProgressView().progressViewStyle(.linear)
        }
    }

    /// "1.3 MB of 3.1 MB" while downloading, as Sparkle shows it; empty otherwise.
    private var statusLine: String {
        guard case .downloading(let release, let progress) = updater.state, progress < 1, release.size > 0 else { return "" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        let received = Int64(Double(release.size) * progress)
        return "\(formatter.string(fromByteCount: received)) of \(formatter.string(fromByteCount: release.size))"
    }

    @ViewBuilder private var statusButton: some View {
        switch updater.state {
        case .idle, .checking, .upToDate, .failed, .available:
            Button(action: close) { Text("Cancel").frame(minWidth: 76) }
                .keyboardShortcut(.cancelAction)
        case .downloading(_, let progress):
            Button { updater.cancelDownload() } label: { Text("Cancel").frame(minWidth: 76) }
                .keyboardShortcut(.cancelAction)
                .disabled(progress >= 1)
        case .ready:
            Button("Install and Relaunch") { updater.restartToUpdate() }
                .keyboardShortcut(.defaultAction)
        case .installing:
            EmptyView()
        }
    }

    private var appIcon: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .frame(width: 64, height: 64)
    }
}

/// The release body (GitHub Markdown) drawn the way Sparkle's web view draws its HTML
/// with WebKit's defaults: 13pt body, headings at 2/1.5/1.17em, list items 40pt in with
/// hanging indents, 8pt page margin, 1em between blocks. Inline Markdown (bold, code,
/// links) is kept within each block.
private struct ReleaseNotesView: View {
    let markdown: String

    private enum Block: Hashable {
        case heading(level: Int, text: String)
        case bullet(depth: Int, text: String)
        case paragraph(String)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    view(for: block)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .frame(maxWidth: .infinity, minHeight: 100, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: .separatorColor)))
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    @ViewBuilder private func view(for block: Block) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(Self.inline(text))
                .font(.system(size: level <= 1 ? 26 : level == 2 ? 19.5 : 15, weight: .bold))
        case .bullet(let depth, let text):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                // WebKit's list disc is larger than the text's own bullet glyph.
                Text(depth == 0 ? "•" : "◦").font(.system(size: 17))
                Text(Self.inline(text))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 13))
            .padding(.leading, 28 + CGFloat(depth) * 40)
        case .paragraph(let text):
            Text(Self.inline(text))
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Headings, list items and paragraphs; consecutive plain lines join into one paragraph.
    private var blocks: [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))) }
            paragraph.removeAll()
        }
        for line in markdown.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flush()
            } else if trimmed.hasPrefix("#") {
                flush()
                let level = trimmed.prefix(while: { $0 == "#" }).count
                blocks.append(.heading(level: level, text: trimmed.dropFirst(level).trimmingCharacters(in: .whitespaces)))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flush()
                let depth = line.prefix(while: { $0 == " " }).count / 2
                blocks.append(.bullet(depth: depth, text: String(trimmed.dropFirst(2))))
            } else if case .bullet(let depth, let text) = blocks.last, paragraph.isEmpty, line.hasPrefix("  ") {
                // A wrapped continuation line of the previous list item.
                blocks[blocks.count - 1] = .bullet(depth: depth, text: text + " " + trimmed)
            } else {
                paragraph.append(trimmed)
            }
        }
        flush()
        return blocks.isEmpty ? [.paragraph("No release notes.")] : blocks
    }

    private static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
