import AppKit
import BastionCore

@MainActor
final class TokenWindow: NSWindowController, NSWindowDelegate {
    private let token: TOTP
    private let code = NSTextField(labelWithString: "")
    private let countdown = NSTextField(labelWithString: "")
    private var timer: Timer?

    init(token: TOTP) {
        self.token = token
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 170),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Bastion · 动态令牌"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        code.font = .monospacedDigitSystemFont(ofSize: 40, weight: .medium)
        code.alignment = .center
        countdown.alignment = .center
        let stack = NSStackView(views: [code, countdown])
        stack.orientation = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(stack)
        if let view = window.contentView {
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                stack.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -32),
            ])
        }
        refresh()
        timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        window.center()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    private func refresh() {
        let now = Date()
        code.stringValue = (try? token.code(at: now)) ?? "不可用"
        countdown.stringValue = "\(token.secondsRemaining(at: now)) 秒后更新"
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        code.stringValue = ""
    }
}
