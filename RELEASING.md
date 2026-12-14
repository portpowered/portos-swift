# Releasing portos-swift

SwiftPM and the Swift Package Index read versions straight from git tags: a release is a bare semver tag
(`0.1.0`, no `v`) on `main`. Nothing is uploaded and there are no registry credentials.

## How a release happens

1. Contract updates arrive as pull requests from the daily **Contract update** workflow
   (`.github/workflows/contract-update.yml`). It reads `next` on `@portpowered/reference-data`; when that is newer
   than `contract.json`'s `referenceData`, it runs `scripts/generate.sh update`, then `swift build` and `swift test`,
   pushes `contract/reference-data-<version>` and opens a pull request whose title starts with `feat!:`, `feat:` or
   `fix:` (from `portos-sdkgen diff`). Run it by hand from the Actions tab with any dist-tag or exact version.
   - A pull request opened with `GITHUB_TOKEN` does not start CI; the workflow already ran the same checks.
     Push an empty commit to the branch (or close and reopen) if you want CI on it.
   - If the repository does not let GitHub Actions create pull requests, the workflow opens an issue linking the
     branch instead. To allow pull requests: Settings > Actions > General > Workflow permissions >
     "Allow GitHub Actions to create and approve pull requests".
2. Pick the version from the commits since the last tag (while at 0.x: `feat!:` and `feat:` bump the minor, `fix:`
   the patch). In one pull request set `PortOSVersion.sdk` in `Sources/PortOS/Runtime/Version.swift`, add a
   `CHANGELOG.md` entry, and merge it.
3. Tag `main` and push the tag:

   ```sh
   git tag 0.1.0 && git push origin 0.1.0
   ```

4. **Release** (`.github/workflows/release.yml`) checks the tag equals `PortOSVersion.sdk`, runs CI on the tag
   (Linux and macOS), and creates the GitHub release. A tag with a suffix (`0.2.0-rc.1`) makes a pre-release.

Never move or delete a pushed tag: SwiftPM caches resolved revisions, so a moved tag breaks consumers. Roll back by
releasing a patch.

## Swift Package Index

The package is listed once `https://github.com/portpowered/portos-swift.git` is in
[SwiftPackageIndex/PackageList](https://github.com/SwiftPackageIndex/PackageList) `packages.json`. After that, the
index picks up new tags by itself. `.spi.yml` asks it to build DocC documentation for the `PortOS` target.

## Generator and contract pins

`contract.json` pins both inputs of `Sources/PortOS/Generated/`:

- `referenceData`: the `@portpowered/reference-data` version. The contract-update workflow moves it.
- `sdkgen`: the `portos-sdkgen` commit (or tag) to run. Move it by hand in a pull request, run
  `scripts/generate.sh`, and commit the result. CI fails if `Sources/PortOS/Generated/` differs from what the pins
  produce.
