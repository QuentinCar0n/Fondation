# Security policy

## Supported versions

Security fixes go into the latest release. Update the macOS app with Fondation > Check for
Updates…, standalone installs with `fondationd update`, Homebrew installs with `brew upgrade`.

## Reporting a vulnerability

Please do not open a public issue. Report privately through GitHub:
**Security > Report a vulnerability** on this repository (private vulnerability reporting).
Include the version (`fondationd --version`, or Settings > About), the platform, the steps to
reproduce and the impact you expect. You should get an answer within 7 days.

## Scope notes

- `fondationd` listens on `127.0.0.1` by default. `--share` opens it to the network for pairing;
  paired devices authenticate with Ed25519 identities and short-lived tickets.
- Agents run with your user's permissions. Fondation does not sandbox them; approvals and
  runtime modes control what they may do.
- Updates are verified before install: Ed25519 signature of the release manifest and of each
  binary, SHA-256 checksum, no downgrade. The macOS app additionally relies on Developer ID
  signing, notarization and Sparkle's EdDSA check. The public key is in
  `packaging/update-public-key.txt`.
