# Contributing

Fork this repository and open a pull request against `main`. Describe the user-visible change, your macOS version, and the tests you ran. For audio changes, distinguish Mac-only and iPhone-assisted checks. Never include pairing QR codes, credentials, audio recordings or private screenshots.

The validation workflow builds the Mac and iPhone apps without a distribution certificate and runs the driver, privacy and encrypted-channel tests on a GitHub-hosted runner. A passing run does not establish hardware compatibility. New contributors may need a maintainer to authorize their first run.

Small documentation and translation fixes may be merged after automated review. Changes to executable code, permissions, installation, workflows or release artifacts require maintainer review. Merging a PR never publishes a signed build. Download official releases only from this repository's Releases page.

## License and distribution

Submit only work you have the right to share under the [MIT license](LICENSE). Unless separately agreed, your contributions are licensed under the same terms. You retain your copyright. Merged changes may ship in signed Mac builds and the free iPhone App Store app. Identify the source, license, attribution and redistribution terms of every third-party dependency, snippet, font or image. Keep required notices intact.

## Building iPhone contributions

Run `xcodegen generate` and open `MacRemote.xcodeproj`. Select the **VoiceRemote** scheme. For a real iPhone, select your own team and replace the example bundle ID with a unique one in your local project. Regenerating the project resets those changes. No release credentials are required. Use a separate test pairing and revoke it afterwards.

For language changes, edit `Scripts/localize_catalog.tsv` and, where appropriate, `Scripts/localize_korean.json`. Run `python3 Scripts/localize_generate.py` with Python 3.12 or newer. Include the resulting string tables in the PR. Check the affected screens on a small display.

The `zsh Tests/Pairing.sh` integration check runs in CI with a loopback-only listener and temporary keychain entries. It stubs the microphone and Skydive. Document physical device and simulator results separately. Do not attach provisioning profiles, device identifiers, personal paths, signing identities or private App Review materials.
