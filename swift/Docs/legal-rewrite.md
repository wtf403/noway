# Noway legal rewrite

The in-app English and Russian policies were rewritten using the community Apple-platform legal drafting skill below. This skill is not authored or endorsed by Apple.

## Sources used

- [privacy-policy skill](https://github.com/rshankras/claude-code-apple-skills/blob/main/skills/legal/privacy-policy/SKILL.md)
- [Document templates](https://github.com/rshankras/claude-code-apple-skills/blob/main/skills/legal/privacy-policy/templates.md)
- [Apple App Review Guidelines, privacy section 5.1](https://developer.apple.com/app-store/review/guidelines/#privacy)

## Source checks

- Apple sign-in requests no name or email scopes in NowayAppleAccount.swift.
- NowayAPIConfiguration.swift defaults to https://noway.video, not a local development server.
- NowayAPIClient.submit sends video, timestamps, city when provided, processing format, job/client ID, and installation owner. Account sessions authenticate private movie requests.
- ClipPlacementView uses Core Location and Apple Maps, including place lookup.
- backend/app/config.py defaults removed clips to a 30-day restore window, and other finished processing jobs to 7-day retention. Deployment overrides were not checked; the policy describes defaults without promising every upload remains for 30 days.
- No advertising, analytics, or purchase SDK was found in the app source checked. Speculative purchase terms were removed.
- EN/RU use the same age statement; language does not establish a user's jurisdiction.
- Contact confirmed by the user: support@noway.video.

## Details still needed for publication

The operator's legal name and address have not been provided. The in-app text identifies the Noway team; this does not establish a legal controller identity. Hosting location, external processing providers, and any international-transfer arrangements need confirmation from the deployed service owner before adding jurisdiction-specific promises. Public legal URLs and App Store Connect declarations were not changed.

## App Store privacy disclosure review

Review these categories against the deployed service before submitting labels:

- User ID: Apple account identifier, installation/owner identifier; app functionality.
- User content, photos or videos: uploaded clips and generated results; app functionality.
- Location: city labels attached to uploads; determine whether Apple's coarse-location definition applies to the final data flow.
- Account-linked private uploads are linked to the signed-in user; guest uploads still have installation identifiers and must not be described as anonymous.
- Optional head-tracking images stay on device; assess them separately from uploaded recording content.
- No email collection through Sign in with Apple is claimed because requested scopes are empty.
- Server access logs and any deployed processing integrations were not audited here.

