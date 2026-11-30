// ios-sdk/Sources/KeyAuthSDK/KeyPromptViewController.swift
#if canImport(UIKit)
import UIKit

/// Built-in UIKit modal prompt for entering, pasting, and verifying a license key.
public final class KeyPromptViewController: UIViewController {
    private let client: LicenseClient
    private let titleText: String
    private let subtitleText: String
    private let getKeyURL: URL?
    private let prefillKey: String?
    private let initialError: String?
    private let onAuthorized: (LicensePayload) -> Void

    private let cardView = UIView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let keyField = UITextField()
    private let errorLabel = UILabel()
    private let submitButton = UIButton(type: .system)
    private let pasteButton = UIButton(type: .system)
    private let getKeyButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)

    public init(
        client: LicenseClient,
        titleText: String,
        subtitleText: String,
        getKeyURL: URL? = nil,
        prefillKey: String? = nil,
        initialError: String? = nil,
        onAuthorized: @escaping (LicensePayload) -> Void
    ) {
        self.client = client
        self.titleText = titleText
        self.subtitleText = subtitleText
        self.getKeyURL = getKeyURL
        self.prefillKey = prefillKey
        self.initialError = initialError
        self.onAuthorized = onAuthorized
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
        if let prefillKey, !prefillKey.isEmpty {
            keyField.text = prefillKey
        }
        if let initialError {
            showError(initialError)
        }
    }

    private func setupUI() {
        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .dark))
        blur.frame = view.bounds
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(blur)

        cardView.translatesAutoresizingMaskIntoConstraints = false
        cardView.backgroundColor = UIColor(red: 0.055, green: 0.075, blue: 0.145, alpha: 0.96)
        cardView.layer.cornerRadius = 18
        cardView.layer.borderWidth = 1.25
        cardView.layer.borderColor = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.45).cgColor
        view.addSubview(cardView)

        titleLabel.text = titleText
        titleLabel.font = .boldSystemFont(ofSize: 20)
        titleLabel.textColor = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 1.0)
        titleLabel.textAlignment = .center

        subtitleLabel.text = subtitleText
        subtitleLabel.font = .systemFont(ofSize: 13)
        subtitleLabel.textColor = UIColor(red: 0.580, green: 0.639, blue: 0.722, alpha: 1.0)
        subtitleLabel.textAlignment = .center
        subtitleLabel.numberOfLines = 0

        keyField.placeholder = "KTAOV-XXXX-XXXX-XXXX"
        keyField.textColor = .white
        keyField.backgroundColor = UIColor(red: 0.043, green: 0.063, blue: 0.125, alpha: 1.0)
        keyField.layer.cornerRadius = 10
        keyField.layer.borderWidth = 1.0
        keyField.layer.borderColor = UIColor(red: 0.165, green: 0.216, blue: 0.369, alpha: 1.0).cgColor
        keyField.textAlignment = .center
        keyField.autocapitalizationType = .allCharacters
        keyField.autocorrectionType = .no
        keyField.heightAnchor.constraint(equalToConstant: 44).isActive = true

        errorLabel.font = .systemFont(ofSize: 12, weight: .medium)
        errorLabel.textColor = UIColor.systemRed
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true

        submitButton.setTitle("Activate", for: .normal)
        submitButton.setTitleColor(.white, for: .normal)
        submitButton.titleLabel?.font = .boldSystemFont(ofSize: 15)
        submitButton.backgroundColor = UIColor(red: 0.388, green: 0.400, blue: 0.945, alpha: 1.0)
        submitButton.layer.cornerRadius = 10
        submitButton.heightAnchor.constraint(equalToConstant: 42).isActive = true
        submitButton.addTarget(self, action: #selector(handleSubmit), for: .touchUpInside)

        pasteButton.setTitle("Paste", for: .normal)
        pasteButton.setTitleColor(.white, for: .normal)
        pasteButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        pasteButton.backgroundColor = UIColor(red: 0.086, green: 0.118, blue: 0.220, alpha: 1.0)
        pasteButton.layer.cornerRadius = 10
        pasteButton.layer.borderWidth = 1.0
        pasteButton.layer.borderColor = UIColor(red: 0.165, green: 0.216, blue: 0.369, alpha: 1.0).cgColor
        pasteButton.heightAnchor.constraint(equalToConstant: 42).isActive = true
        pasteButton.addTarget(self, action: #selector(handlePaste), for: .touchUpInside)

        let buttonRow = UIStackView(arrangedSubviews: [submitButton, pasteButton])
        buttonRow.axis = .horizontal
        buttonRow.spacing = 10
        buttonRow.distribution = .fillEqually

        getKeyButton.setTitle("Get Key Free (24h)", for: .normal)
        getKeyButton.setTitleColor(.white, for: .normal)
        getKeyButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        getKeyButton.backgroundColor = UIColor(red: 0.055, green: 0.455, blue: 0.720, alpha: 1.0)
        getKeyButton.layer.cornerRadius = 10
        getKeyButton.layer.borderWidth = 1.0
        getKeyButton.layer.borderColor = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.65).cgColor
        getKeyButton.heightAnchor.constraint(equalToConstant: 40).isActive = true
        getKeyButton.isHidden = (getKeyURL == nil)
        getKeyButton.addTarget(self, action: #selector(handleGetKey), for: .touchUpInside)

        spinner.color = .white
        spinner.hidesWhenStopped = true

        let stack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel, keyField, errorLabel, buttonRow, getKeyButton, spinner])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(stack)

        NSLayoutConstraint.activate([
            cardView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            cardView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            cardView.widthAnchor.constraint(equalToConstant: 320),

            stack.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -22),
            stack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -20)
        ])
    }

    @objc private func handlePaste() {
        if let text = UIPasteboard.general.string {
            keyField.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    @objc private func handleGetKey() {
        guard let url = getKeyURL else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    @objc private func handleSubmit() {
        let key = keyField.text ?? ""
        errorLabel.isHidden = true
        submitButton.isEnabled = false
        spinner.startAnimating()

        client.verify(key: key) { [weak self] result in
            guard let self else { return }
            self.spinner.stopAnimating()
            self.submitButton.isEnabled = true

            switch result {
            case .success(let payload):
                self.dismiss(animated: true) {
                    self.onAuthorized(payload)
                }
            case .failure(let error):
                self.showError(error.localizedDescription)
            }
        }
    }

    private func showError(_ message: String) {
        errorLabel.text = message
        errorLabel.isHidden = false
    }
}
#endif
