#if os(iOS)
import SwiftUI

struct NowayLegalSection: Identifiable {
    let heading: String
    let body: String
    var id: String { heading }
}

enum NowayLegalPolicy: String, CaseIterable, Identifiable {
    case terms, privacy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .terms: return NowayLocalized("Terms of Service")
        case .privacy: return NowayLocalized("Privacy Policy")
        }
    }

    var shortTitle: String {
        switch self {
        case .terms: return NowayLocalized("Terms")
        case .privacy: return NowayLocalized("Privacy")
        }
    }

    var summary: String {
        switch self {
        case .terms: return NowayLocalized("The rules for using Noway and the memories you capture.")
        case .privacy: return NowayLocalized("What Noway stores on your device and what leaves it.")
        }
    }

    var sections: [NowayLegalSection] {
        switch self {
        case .terms:
            return [
                NowayLegalSection(
                    heading: NowayLocalized("Using Noway"),
                    body: NowayLocalized("By using Noway, you agree to these terms. Noway lets you record short clips and view spatial memories. Use the app only where lawful and with any consent or supervision required by the law that applies to you.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Account and Apple"),
                    body: NowayLocalized("Sign in with Apple is used for account features and private movie uploads. We request an Apple-provided account identifier, not your name or email. Keep access to your Apple account secure. Older guest clips and public sample profiles are separate from your signed-in account.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Your content"),
                    body: NowayLocalized("You keep ownership of your recordings. You give Noway permission to store, process, convert, and play your content to provide the features you request, and to share it when you choose to do so. This permission does not transfer ownership. Only upload content you have the right to use.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Capture responsibly"),
                    body: NowayLocalized("Respect other people's privacy, image rights, and intellectual property. Obtain permission where required before recording or sharing. Do not use Noway for harassment, unlawful surveillance, infringement, or other unlawful activity. Do not interfere with the service or access another person's content without authorization.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Processing and availability"),
                    body: NowayLocalized("Preparing a spatial memory requires uploading your clip to the processing service. Results depend on the recording and available processing features. Demonstration results, when offered, are examples rather than a conversion of your recording. We do not guarantee uninterrupted service or a particular result. Keep a separate copy of recordings you want to preserve.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Apple services"),
                    body: NowayLocalized("Your use of Apple services is also subject to Apple's applicable terms. Where Apple's Standard End User License Agreement applies to your App Store download, it governs the app license. Apple is not responsible for operating Noway's processing service.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Liability"),
                    body: NowayLocalized("The app and processing features are provided as available. To the extent permitted by law, we exclude implied warranties and liability for indirect or consequential loss. Nothing in these terms excludes liability that cannot legally be excluded or limits your mandatory consumer rights.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Changes and ending use"),
                    body: NowayLocalized("You can stop using Noway at any time. Account deletion is available in Preferences; content deletion is described in the Privacy Policy. We may update these terms as the service changes and will show the revised date here. Changes apply prospectively, subject to any notice or consent required by law. For questions, contact support@noway.video.")
                )
            ]
        case .privacy:
            return [
                NowayLegalSection(
                    heading: NowayLocalized("About this policy"),
                    body: NowayLocalized("This policy explains how the Noway team handles information when you use the app and its processing service. For privacy questions or requests about your information, contact support@noway.video.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Data on your device"),
                    body: NowayLocalized("Noway stores downloaded memories, local recordings, favorites, trips, and preferences on your device. Account session credentials are stored in the device's Keychain. Local storage is separate from copies uploaded to the service.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Account information"),
                    body: NowayLocalized("When you sign in with Apple, Noway receives an Apple-provided identifier and authentication information to create and secure your session. We do not request your name or email from Apple. The account service stores the identifier, session records, and authorization information needed to revoke Apple access.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Camera"),
                    body: NowayLocalized("The rear camera records short clips when you start recording. Optional head tracking uses the front camera during supported playback and can be turned off in Settings. Head-tracking camera images are processed on the device and are not saved or uploaded. Noway does not request microphone access or record audio during capture.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Location"),
                    body: NowayLocalized("If you choose My Location and allow access, Noway uses your location to center the map and help you mark a place. You can choose a place manually instead and revoke location permission in iOS Settings. The city label you attach to a clip can be sent with the upload. Apple provides map and place-search services under its own privacy terms.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Processing server"),
                    body: NowayLocalized("When you save a clip for processing, Noway uploads the video, a city label if provided, capture or upload timestamps, the selected processing format, and random job and installation identifiers. Signed-in requests also use your account session. This information is used to prepare and deliver your memory, show job status, and manage your clips. The default service is https://noway.video. If you configure a different server, its operator receives the upload and controls that server's handling of it.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Sharing"),
                    body: NowayLocalized("Uploading for processing sends a copy to the service even if you do not share it with anyone else. Using the system share sheet sends the content you select to your chosen destination, whose privacy rules then apply. A published share link, where available, can be opened and forwarded by anyone who has it. Noway does not automatically save recordings to your photo library.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("No tracking or sale"),
                    body: NowayLocalized("Noway does not include advertising or third-party analytics SDKs and does not sell personal information or share it for cross-app advertising. Apple processes information for its own services under its Privacy Policy: https://www.apple.com/legal/privacy/.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Service access and security"),
                    body: NowayLocalized("The processing service and its processing workers handle uploaded files to prepare results. People administering the service may access stored data to operate it and resolve problems. The default service uses HTTPS. A custom server may offer different safeguards; check its operator's practices before sending private content.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Retention and deletion"),
                    body: NowayLocalized("Local content remains until you remove it or the app's stored data. Archiving an uploaded clip hides it from your gallery and keeps it in the service so you can restore it; archived clips are deleted when you delete your account. Other processing files may be removed earlier under the service's retention settings. A different server may use different periods. Copies already shared with others are outside Noway's control.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Account deletion"),
                    body: NowayLocalized("Open Preferences and choose Delete account to remove your Apple-linked account and its sessions and revoke Apple authorization. Guest content and the local gallery are separate; deleting an account does not itself remove those copies. Remove clips separately and contact support@noway.video if you need help identifying or deleting remaining service data.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Your choices and rights"),
                    body: NowayLocalized("You can manage camera and location permissions in iOS Settings, turn off head tracking, and delete content or your account in the app. Depending on applicable law, you may also request access, correction, deletion, or a portable copy of personal data, object to or restrict processing, withdraw consent, and complain to a data protection authority. Send requests to support@noway.video; we may need information to verify that the data is yours.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Children"),
                    body: NowayLocalized("Noway is not directed to children under 13. If you believe a child has provided personal information through the service, contact support@noway.video so we can investigate and address the request.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Changes and contact"),
                    body: NowayLocalized("We may update this policy when the app or its data practices change. The revised date appears here. Where required by law, we will provide notice or seek consent before using information for a new purpose. Contact the Noway team at support@noway.video.")
                )
            ]
        }
    }
}

struct NowayLegalSheet: View {
    let policy: NowayLegalPolicy
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(policy.title)
                            .font(.title2.weight(.bold))
                            .accessibilityAddTraits(.isHeader)
                        Text(policy.summary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        NowayText("Last updated December 2026")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    ForEach(policy.sections) { section in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(section.heading)
                                .font(.headline)
                            Text(section.body)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
            }
            .scrollIndicators(.hidden)
            .navigationTitle(Text(policy.shortTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(NowayLocalized("Done")) { dismiss() }
                }
            }
        }
    }
}
#endif
