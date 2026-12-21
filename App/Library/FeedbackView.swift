import MessageUI
import SwiftUI
import UIKit

/// A short feedback form. Sending hands the message to the Mail app, so the
/// app itself never collects or transmits anything.
struct FeedbackView: View {
    static let address = "hello@minskylabs.com"

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var message = ""
    @State private var includeDetails = true
    @State private var composing = false
    @State private var noMail = false

    private var trimmed: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $message)
                        .frame(minHeight: 160)
                } header: {
                    Text("What's on your mind?")
                } footer: {
                    Text("Bugs, ideas, scans that came out badly. Anything helps.")
                }
                Section {
                    Toggle("Include app and device details", isOn: $includeDetails)
                } footer: {
                    Text(includeDetails ? Self.details : "Only your message will be sent.")
                }
                Section {
                    Button {
                        send()
                    } label: {
                        Label("Send with Mail", systemImage: "paperplane.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(trimmed.isEmpty)
                } footer: {
                    Text("This opens an email to \(Self.address) that you send yourself, so replies come back to your own address. Shapeloom doesn't collect anything.")
                }
            }
            .navigationTitle("Send feedback")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .sheet(isPresented: $composing) {
                MailComposer(recipient: Self.address, subject: Self.subject, body: bodyText) { sent in
                    composing = false
                    if sent { dismiss() }
                }
                .ignoresSafeArea()
            }
            .alert("No mail app is set up", isPresented: $noMail) {
                Button("Copy address") { UIPasteboard.general.string = Self.address }
                Button("OK", role: .cancel) {}
            } message: {
                Text("You can email \(Self.address) from any device.")
            }
        }
    }

    private var bodyText: String {
        includeDetails ? "\(trimmed)\n\n--\n\(Self.details)" : trimmed
    }

    private func send() {
        if MFMailComposeViewController.canSendMail() {
            composing = true
            return
        }
        // Apple Mail isn't set up; another mail app may still handle mailto.
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = Self.address
        components.queryItems = [
            URLQueryItem(name: "subject", value: Self.subject),
            URLQueryItem(name: "body", value: bodyText),
        ]
        guard let url = components.url else {
            noMail = true
            return
        }
        openURL(url) { accepted in
            if accepted { dismiss() } else { noMail = true }
        }
    }

    private static let subject = "Shapeloom feedback"

    private static var details: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Shapeloom \(version) (\(build)) · \(FaceCaptureRecorder.deviceModel) · iOS \(UIDevice.current.systemVersion)"
    }
}

private struct MailComposer: UIViewControllerRepresentable {
    let recipient: String
    let subject: String
    let body: String
    let onFinish: (_ sent: Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let controller = MFMailComposeViewController()
        controller.mailComposeDelegate = context.coordinator
        controller.setToRecipients([recipient])
        controller.setSubject(subject)
        controller.setMessageBody(body, isHTML: false)
        return controller
    }

    func updateUIViewController(_ controller: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let onFinish: (Bool) -> Void
        init(onFinish: @escaping (Bool) -> Void) { self.onFinish = onFinish }

        func mailComposeController(_ controller: MFMailComposeViewController,
                                   didFinishWith result: MFMailComposeResult, error: Error?) {
            onFinish(result == .sent)
        }
    }
}
