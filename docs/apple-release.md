# Apple SDK releases

The release rail in `hopmesh/hop` publishes the SwiftPM mirror. It uses the signed native bundle from a successful `main` push and verifies the source's `CI gate` before publishing.

For the Apple mirror, `tools/release/publish.py` finds a commit whose tree matches the Copybara export of the authorized source. It creates a tag-only child of that commit with the `CHop` binary URL and checksum updated for the release. `tools/apple-pin-guard.py` checks that manifest against the bundle's xcframework and the Swift sources before publication. The mirror's `main` stays on the exported source.

The rail creates a draft release, uploads `libhop.xcframework.zip`, creates the version tag, and publishes the release. The tag on `hopmesh/hop` is created after the mirrors. It starts the registry publication stage.

To inspect an existing signed bundle and its matching mirror commits without publishing, run:

```sh
python3 tools/release/publish.py --dry-run --version X.Y.Z --source FULL_SOURCE_SHA
```

The command checks CI and bundle provenance, downloads the bundle into a disposable temporary directory, and prints the matching mirror commits. It makes no repository or remote changes.

The former mirror-side release, sync-back, and CocoaPods publishing workflows are retired. Mirror contributions use the canonical component sync dispatch import path.
