# Make a new release

A release has two parts:

1. **peridiod.** You push a tag. The `Build and Push Release` workflow then makes the GitHub release, the Docker images, and the deb and rpm packages.
2. **meta-peridio.** Yocto users build peridiod from the recipe in [meta-peridio](https://github.com/peridio/meta-peridio). The recipe points to one peridiod commit. Until you update the recipe, Yocto users keep the previous version.

The examples use `3.5.0` and the previous version `3.4.1`. Use your versions.

## 1. Before you start

1. Create a Linear issue for the release (for example `Release peridiod 3.5.0`), and link the issues of the changes it contains. Its identifier (for example `ENG-2979`) starts the title of the release PR. PRs for the changes use the identifier of their own issue.
2. Make sure that the `Build and test` check on the latest commit of `main` passes (see the commit's checks on GitHub). `mix hex.audit` fails when a new advisory is published for a dependency, even if no code changed. Fix advisories in a separate PR before the release PR, for example `ENG-2979: Update cowboy, cowlib, plug and ranch for new hex.audit advisories`.
3. Fetch the latest commits and tags with `git fetch origin --tags`, then list the changes since the last tag with `git log <last tag>..origin/main`. Each one needs an entry in `CHANGELOG.md`. PRs do not have to add their own entry, so you write the missing ones in the release PR.
4. Choose the version. Use a minor version (`3.5.0`) if the release has new features, and a patch version (`3.4.2`) if it has only fixes.

## 2. Release PR

1. Set `VERSION` to `3.5.0`.
2. In `CHANGELOG.md`, add a section `## 3.5.0` at the top, or change `## Unreleased` to `## 3.5.0` if there is one. The heading must be the same as the tag. CI uses the text in this section as the release notes and the package notes.
3. Group the entries under `* Upgrade notes`, `* Enhancements` and `* Bug fixes`, and start each entry with an area tag such as `[Cloud]`, `[SOC2]` or `[Release]`. Look at the section of the previous release for the style. If a release has no code changes, say so in one sentence and point to the release with the upgrade notes.
4. If a change has an effect on devices after an update (for example a new default, a stricter check, a restart, or a build-time option), add it to the `Upgrade notes` list at the top of the section. Say what the device does and how to change it.
5. Name the PR `ENG-2979: Release 3.5.0`, where `ENG-2979` is the release issue. Open it into `main`, and merge it after review and after CI passes. Squash the merge, and keep the PR number in the commit title, as in `ENG-2979: Release 3.5.0 (#106)`.

## 3. Tag

```bash
git checkout main && git pull
cat VERSION          # must be 3.5.0
git tag 3.5.0
git push origin 3.5.0
```

1. Do not use a `v` prefix.
2. The tag must be the same as `VERSION`. `mix release` makes `peridiod-<VERSION>.tar.gz`, and the deb and rpm jobs look for `peridiod-<tag>.tar.gz`. If they are different, these jobs fail.
3. Tag the merge commit of the release PR on `main`.

## 4. CI

The tag starts `.github/workflows/build_push_release.yml`:

1. `create_release`: makes the GitHub release from the `## 3.5.0` section of `CHANGELOG.md`.
2. `create_container_images` and `create_container_manifest`: push `peridio/peridiod:3.5.0`, `3.5.0-arm64` and `3.5.0-amd64`, and move `latest` to `3.5.0`.
3. `create_debs`: jammy and noble, arm64 and amd64.
4. `create_rpms`: rhel9, arm64 and amd64.

When the workflow is done, the release has 4 deb files and 2 rpm files. Check with `gh release view 3.5.0`. For a stable version (no `-` in the tag), also check that `peridio/peridiod:latest` points to it. A prerelease tag, such as `3.5.0-rc.1`, does not move `latest`. The deb packages use the tag as their version, so `dpkg` sorts `3.5.0-rc.2` above `3.5.0`. Keep prerelease packages off production devices. A test device that installed one needs an explicit downgrade to get `3.5.0`, because the stable package is not a normal upgrade for it.

If a job fails because of a transient problem, such as a network error, re-run that job. A re-run uses the source tree at the tagged commit. If the fix changes any file in that tree (the workflows, `release/`, `mix.lock` or code) and was merged after the tag, a re-run does not use it. Make a new tag instead: the next patch version for a stable release, or the next prerelease tag (for example `3.5.0-rc.2`) for a prerelease, so that a fix does not publish a stable release or move `latest`. `create_release` skips a release that exists, and the uploads replace files that are already there. Do not delete or move a tag after its packages are published.

Do not re-run any job that makes `create_container_manifest` run again for an older stable tag after a newer stable release exists. That includes re-running the whole workflow, and re-running `create_release` or `create_container_images`, because their dependent jobs run again. The manifest job moves `peridio/peridiod:latest` back to the version of that tag. Re-running only `create_debs` or `create_rpms` does not move `latest`.

## 5. meta-peridio

Update the recipe on each branch: `kirkstone`, `scarthgap` and `main`. The recipe files are the same on all three branches.

```bash
git checkout kirkstone && git pull
git checkout -b peridiod-3.5.0-kirkstone
git mv recipes-peridio/peridiod/peridiod_3.4.1.bb recipes-peridio/peridiod/peridiod_3.5.0.bb   # the file of the previous version
```

Edit `recipes-peridio/peridiod/peridiod_3.5.0.bb`:

```
require peridiod.inc

PV = "3.5.0"

SRCREV = "<full 40-character SHA of the 3.5.0 tag>"
SRCBRANCH = "main"
```

Get the SHA with `git rev-parse 3.5.0^{commit}` in peridiod. Commit with the message `peridiod: v3.5.0 release`, and open a PR into the branch. Do the same for `scarthgap` and `main`.

## 6. After the release

1. Move the release issue and the issues of its changes to `Done`.
2. Tell the people who waited for the release: the customers who reported the problems, and the teams that depend on the fix. Devices that do not update keep the old behavior.
