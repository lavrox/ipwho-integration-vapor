# Contributing to IPWhoVapor

Notes for maintainers. To use the package, see the [README](README.md).

## Development

```bash
swift test                    # real Vapor applications against a stand-in API
./scripts/check-package.sh    # builds and starts the example package
```

CI (`.github/workflows/ci.yml`) runs the tests on every pull request on Swift 6.2 and 6.4 (Linux), and the example check on 6.4. It has no API key and makes no calls to api.ipwho.org. The build folder is cached because compiling Vapor is most of the run.

`Tests/IPWhoVaporTests/reply-91.0.0.1.json` is a reply captured from the live API.

The version sent in the `User-Agent` is `ipwhoVersion` in `Sources/IPWhoVapor/Client.swift`; keep it the same as the release tag.

## Publishing

Swift packages are installed straight from the git repository, so a release is a tag:

1. Make the repository public.
2. Delete the "Until the first release" line from the README.
3. Tag `main` with the version, for example `0.1.0`, and push the tag.

The [Swift Package Index](https://swiftpackageindex.com/add-a-package) lists public packages on request.

## Layout

`Sources/IPWhoVapor` (middleware, country rules, cache and transport) · `Tests/IPWhoVaporTests` · `example/` (a separate package) · `scripts/check-package.sh`.
