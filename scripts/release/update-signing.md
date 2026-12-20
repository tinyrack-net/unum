# Provision desktop update signing

Without keys, the draft workflow uploads the original CI artifacts unchanged.
Manual installs and manual updates retain GitHub's file size and SHA-256 checks.
Unattended updates additionally require the public key compiled into the installed
client and a signed target release. Neither value can be bootstrapped from an
unsigned release. Users must first install a trusted key-bearing build manually.

1. Protect the main branch, release workflow, and Actions settings. Generate a
   dedicated Ed25519 key pair in a trusted operator environment. For example,
   with Python `cryptography` and an authenticated GitHub CLI, this provisions
   the repository settings without printing the private seed or passing it as a
   command-line argument. Follow your key custody policy for secure retention.

   ```python
   import base64, subprocess
   from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
   from cryptography.hazmat.primitives.serialization import Encoding, PrivateFormat, PublicFormat, NoEncryption

   key = Ed25519PrivateKey.generate()
   seed = key.private_bytes(Encoding.Raw, PrivateFormat.Raw, NoEncryption())
   public = key.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
   for kind, name, value in [('secret', 'UNUM_UPDATE_SIGNING_SEED', seed),
                             ('variable', 'UNUM_UPDATE_PUBLIC_KEY', public)]:
       subprocess.run(['gh', kind, 'set', name, '--repo', 'tinyrack-net/unum'],
                      input=base64.b64encode(value), check=True)
   ```

2. Both settings are standard padded Base64 of **32 raw bytes** each. Only the
   public variable goes into desktop builds (`--dart-define=UNUM_UPDATE_PUBLIC_KEY=...`).
   Never put the seed in build flags, source, artifacts, or chat. Run fresh main CI
   **after** provisioning; earlier builds do not acquire this key retroactively.
3. Run **Prepare Unum release** for that build. The isolated signing step uses
   Ubuntu's `/usr/bin/python3` with `python3-cryptography`. Partial or mismatched
   provisioning stops draft creation. Review the selected SHA and inspect
   `release.json` for `update_signature` before publishing. The workflow refreshes
   `SHA256SUMS` for the changed manifest. No extra release assets are required.
4. Keep the same pair across releases. Rotation requires a trusted manual install
   of the new key-bearing client. If a key is compromised, stop signing and
   distribute replacement builds independently; removing the Actions secret
   cannot revoke trust in clients already installed.

## Signature contract

`update_signature` is standard Base64 of the Ed25519 signature over ASCII:
`unum-updates-v1` + LF, the exact `version` without `v` + LF, then for each
`sha256` entry sorted by ASCII filename, lowercase hex digest + two spaces +
filename + LF. Only the version and asset index are authenticated, not JSON
formatting, image references, or other fields. The signed digest must match
GitHub metadata and the downloaded bytes. This protects against asset replacement,
not a compromised signing workflow or a malicious build selected for signing.
