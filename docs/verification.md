# Verification

```sh
swift test
swift test --package-path Tools/DevelopmentProbe
xcodebuild -scheme CloudKitStash -configuration Release \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

Tests use synthetic records, SQLite in isolated temporary directories and an injected backend. No live CloudKit subscriptions, accounts, zones, writes or schema are needed. Actual signed iOS/macOS network interoperability, native CloudKit delta semantics and push delivery are not verified; the delta state machine is tested with synthetic pages. A separate [opt-in macOS Development probe](../Tools/DevelopmentProbe/README.md) is prepared for isolated synthetic real-server validation under explicit approval. Public CI only builds it and runs the offline safety tests; no executable live invocation, credentials, signing or schema changes.

[Back to CloudKitStash](../README.md)
