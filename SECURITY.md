# Security and Privacy

Say It processes selected and copied text locally. It does not use analytics,
telemetry, cloud inference, passive clipboard or microphone monitoring, Apple
Events, or broad filesystem access. Its optional selection shortcut uses a
dedicated Accessibility helper only when the user explicitly configures access
or invokes that shortcut.

The app stores only cleaned plain text in history. Diagnostic events use stable
codes and allowlisted numeric or categorical metadata; source text, access
tokens, local paths, exported filenames, machine names, and account names are
not accepted by the diagnostic API.

Hugging Face tokens for gated models are stored in the macOS Keychain. Model
snapshots are pinned to an immutable revision and installed inside the
sandboxed App Group container.

The menu-bar app and bundled CLI communicate with the per-user speech agent over
XPC. In all builds, the speech agent and the unsandboxed selection helper each
check that the client has the same effective user ID as the service.

In release builds, both services also check the Apple Developer ID Application
certificate chain, the Say It signing team ID, and the client's bundle
identifier. The speech agent accepts the app or CLI bundle identifier. The
selection helper accepts only the app's bundle identifier. Builds with
`DEBUG` or `SAYIT_LOCAL_BUILD` skip these code signing checks.

The selection helper exposes only authorization status, an authorization prompt,
and an on-demand selected-text read. It does not monitor selection changes.
Service lifecycle and API-token administration are never exposed over HTTP.

The optional HTTP API is disabled by default and binds only to `127.0.0.1`.
It validates the loopback Host header, has no permissive CORS policy, limits
request sizes and per-token request rates, and accepts authentication only as
`Authorization: Bearer …`. API secrets contain 256 random bits, are displayed
once, and are stored only as SHA-256 digests plus non-secret metadata in
Keychain. Submitted text and bearer tokens are excluded from normal logs.

The `state:read` scope lets token holders read non-secret settings and the text
currently being spoken through `GET /v1/state` and `GET /v1/events`. They can
also list speech jobs and read individual job details.

Loopback HTTP is intended for local automation. A future network-accessible
mode would require HTTPS and certificate management; changing the bind address
is not supported.

Please report security issues privately to the repository owner rather than
opening a public issue with sensitive logs.
