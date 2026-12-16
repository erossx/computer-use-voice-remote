# Contributing

Fork this repository and open a pull request against `main`. Describe the user-visible change, your macOS version, and the tests you ran. For audio changes, distinguish Mac-only and iPhone-assisted checks. Never include pairing QR codes, credentials, audio recordings or private screenshots.

The Mac validation workflow builds without a distribution certificate and runs the driver, privacy and encrypted-channel tests on a GitHub-hosted runner. A passing run does not establish hardware compatibility. New contributors may need a maintainer to authorize their first run.

Small documentation and translation fixes may be merged after automated review. Changes to executable code, permissions, installation, workflows or release artifacts require maintainer review. Merging a PR never publishes a signed build. Download official releases only from this repository's Releases page.
