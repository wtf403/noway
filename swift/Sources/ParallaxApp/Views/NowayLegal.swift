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
                    body: NowayLocalized("Use Sign in with Apple to open Noway. Existing guest clips and public profiles stay separate from your account.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Your content"),
                    body: NowayLocalized("You keep ownership of the clips you capture. You give Noway permission to store and play those clips on your device and to upload them to the preparation server so they can be converted into a spatial memory.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Capture responsibly"),
                    body: NowayLocalized("Only record people and places with permission. Do not use Noway to harass, surveil, or violate someone else's privacy or other rights.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Preview features"),
                    body: NowayLocalized("Some preparation results come from sample content and are labeled as mock in the app; uploaded clips are not converted yet. Features may change or stop working, and the app is provided as is, without warranties.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Acceptable use"),
                    body: NowayLocalized("Do not use Noway for unlawful, harmful, or infringing activity, or try to disrupt the app or the servers it talks to.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Apple services"),
                    body: NowayLocalized("Apple's own terms may apply to Apple-provided features and hardware.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Changes"),
                    body: NowayLocalized("These terms may be updated as the app changes. If you do not agree with an update, stop using the app.")
                )
            ]
        case .privacy:
            return [
                NowayLegalSection(
                    heading: NowayLocalized("Data on your device"),
                    body: NowayLocalized("Noway uses an Apple-provided identifier to recognize your account. We do not request your name or email. A session is kept in this device’s Keychain; the account service stores your identifier and the authorization needed to revoke access.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Camera"),
                    body: NowayLocalized("Noway uses the rear camera while you are recording a clip, and recordings are limited to five seconds. While you view a parallax scene, head tracking may use the front camera on your device; it can be turned off in Settings, and face images are not stored or sent anywhere. Noway does not record audio or request the microphone.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Sharing"),
                    body: NowayLocalized("Noway does not write to your photo library. Clips stay inside the app until you share one through the system share sheet.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Processing server"),
                    body: NowayLocalized("When you save a clip, the clip file, its capture time, an optional city, and a random client identifier for that job are sent to the preparation server configured in the app so it can be converted into a spatial memory. The default server is for local development. Do not send private footage to a server you do not trust.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("No tracking or sale"),
                    body: NowayLocalized("Noway does not include advertising or third-party analytics in this preview, and it does not sell your data.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Retention and deletion"),
                    body: NowayLocalized("To delete an Apple-linked Noway account, open Preferences and choose Delete account. This revokes Apple authorization and removes the account and its sessions. Guest clips are separate; deleting an account does not delete the gallery on your phone.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Children"),
                    body: NowayLocalized("Noway is not directed to children under 13.")
                ),
                NowayLegalSection(
                    heading: NowayLocalized("Changes"),
                    body: NowayLocalized("This policy may be updated as the app changes. The latest text is shown in this screen.")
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
