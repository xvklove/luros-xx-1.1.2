import UIKit

/// Shares persist a batch; opening Luros and sending remain reader actions.
final class ShareViewController: UIViewController {
    private let status = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let cancelButton = UIButton(type: .system)
    private var receiver: ShareReceiver?
    @objc private dynamic var started = false
    @objc private dynamic var failure: Error?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        status.text = String(localized: "Saving to Luros…")
        status.numberOfLines = 0
        status.textAlignment = .center
        cancelButton.setTitle(String(localized: "Cancel"), for: .normal)
        cancelButton.addTarget(self, action: #selector(cancelShare), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [spinner, status, cancelButton])
        stack.axis = .vertical
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24)
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        spinner.startAnimating()
        let receiver = ShareReceiver()
        self.receiver = receiver
        receiver.start(extensionContext?.inputItems ?? []) { [weak self] error in
            guard let self else { return }
            spinner.stopAnimating()
            cancelButton.isEnabled = true
            if let error {
                failure = error
                status.text = error.localizedDescription
                cancelButton.setTitle(String(localized: "Close"), for: .normal)
            } else {
                status.text = String(localized: "Saved. Open Luros to review your attachments.")
                cancelButton.setTitle(String(localized: "Done"), for: .normal)
                extensionContext?.completeRequest(returningItems: nil)
            }
            self.receiver = nil
        }
    }

    @objc private dynamic func cancelShare() {
        if let receiver {
            cancelButton.isEnabled = false
            receiver.cancel()
        } else if let failure {
            extensionContext?.cancelRequest(withError: failure)
        } else {
            extensionContext?.completeRequest(returningItems: nil)
        }
    }
}
