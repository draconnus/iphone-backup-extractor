# Contributing

Use generated fixtures only. Never send or commit backups, passwords, keys,
media, screenshots, logs, reports, device details, database files, personal
paths or identifiers. Do not ask another person for these. Describe failures
using synthetic steps, generic error wording and version numbers only.

Work in a fresh checkout separate from active imports. Run `sh test.sh` and
`sh build.sh` on macOS. Tests must not request Photos access, launch the app,
contact a service or touch a real library. Add mock regression cases for
changes to cancellation, duplicate checks, staging or import behavior.

Keep backup access read-only and authorized. Preserve explicit confirmation
before Photos writes and local-only comparisons. Use Apple SDKs and system
libraries only. Explain behavior changes and remaining limitations.

The ignore file denies new paths by default. Explicitly allowlist reviewed
source files; never force-add a folder. Review the entire staged diff and
public commit identity before committing. Contributions are under the
[MIT License](LICENSE).
