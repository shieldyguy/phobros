# Phobros

Overdub with your bros, right in the Messages thread. Cambruh records the take, Phobros is the stack of layers.

Right now this is a probe build. It answers three questions on a real phone with the Lakehouse board plugged in:

1. Does the iMessage extension see the board's USB input, all channels, at 48k?
2. Can it play a backing track out while recording every input channel?
3. Does a multichannel CAF survive being sent through Messages?

Same probe screen runs in the app and in the iMessage extension, so the two can be compared.

## Build

No local Xcode. Every push to `main` builds on GitHub's macOS runners (`xcodegen` generates the project from `project.yml`) and uploads to TestFlight, about a minute from push to "Upload succeeded"; Apple then takes a couple more minutes to process the build.

How it stays fast: one compile (the archive), unsigned, signed once at export; the ipa goes up through the App Store Connect Build Uploads API (`scripts/upload_build.py`) instead of Xcode's uploader; compiled asset catalogs are cached between runs (`scripts/actool_cache.py`), since Xcode's asset compiler is the slowest thing on a fresh runner. If a shortcut fails the run falls back to a development-signed archive and Xcode's uploader on its own. To force that route, run the workflow by hand with `slow_path` ticked. Adding an `.entitlements` file switches to the signed archive automatically.

The "TestFlight status" workflow lists the latest builds, how they processed, and any errors Apple attached to an upload.

Repo secrets: `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` (the full .p8 contents), `APPLE_TEAM_ID`. Without them the workflow stops after an unsigned compile check.
