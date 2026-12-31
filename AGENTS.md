# Repository instructions

NetNewsList is a personal, iCloud-only reading list for Mac and iPhone, forked from NetNewsWire. Pages are saved by URL or imported as documents, synced through the user's private CloudKit database, and read offline. There are no feeds, no other accounts, and no servers.

Before changing sync, retention, account, extraction, backup, or ingress code, read `Technotes/NetNewsList/ReadingList.md`.

## Verify locally

There is no remote CI; all builds are warnings-as-errors. Run locally before pushing:

```bash
./scripts/check-invariants.sh

xcodebuild test -project NetNewsWire.xcodeproj -scheme NetNewsWire -testPlan NetNewsWire-CI \
  -destination "platform=macOS,arch=arm64" -derivedDataPath /tmp/nnl-dd \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM= \
  PROVISIONING_PROFILE_SPECIFIER= 'EXCLUDED_SOURCE_FILE_NAMES=$(inherited) *.applescript'

nsim exec NetNewsList -- xcodebuild test -project NetNewsWire.xcodeproj -scheme NetNewsWire-iOS \
  -testPlan NetNewsWire-iOS -destination '{destination}' -derivedDataPath /tmp/nnl-ios-dd \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM= \
  PROVISIONING_PROFILE_SPECIFIER=
```

- Always pass a scratchpad `-derivedDataPath` (separate per parallel agent) to stay out of Xcode's DerivedData.
- Run `scripts/unregister-stale-builds.sh` after Mac builds so scratchpad `.app` bundles don't accumulate in LaunchServices / Services menu.

## Safety and conventions

- Unsigned processes trap if `CKContainer` is created (`Platform.isRunningUnitTests` avoids CloudKit). Never launch signed apps, `scripts/mine.sh`, `scripts/install-mac.sh`, `scripts/install-mac-user.sh`, `scripts/release-work-mac.sh`, or `-NetNewsListICloudTransport web` without asking — they touch real iCloud data, user installs, or public GitHub releases. Never open `scripts/build-work-mac.sh`'s output on this Mac (it claims `netnewslist://`).
- Keep `origin` (`okbytes/NetNewsList`, public) as the only remote. Never commit `local-config.json` or licensed fonts.
- Commit messages: one plain sentence, no agent attribution lines.
- UI behavior is not covered by device tests; record manual device checks for the user in `TODO-Brett.md`.
