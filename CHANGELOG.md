# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [1.1.0] - 2026-12-27

## [1.0.0] - 2026-11-28

### Added

- Native macOS 14+ app to search, filter, and sort installed applications by size
  or last-opened date, including apps in subfolders of the standard application
  directories.
- Disk-use measurement for app bundles and bundle-identifier-related user
  Library files, with incomplete or inaccessible measurements shown as lower
  bounds and container scans deferred behind an explicit choice.
- Single-app and batch removal with exact-path review, opt-in choices for
  higher-risk related files, and shared-file protection. Uninstall rechecks
  file identity before moving items to the Trash and requests macOS
  administrator authorization when needed.
- Vendor uninstaller discovery, removal receipts, and a removal history with
  Put Back for items whose Trash location and identity can be verified.
- Project tooling: `scripts/build.sh` and `scripts/release.sh`, CI and
  tag-triggered release workflows, Dependabot, the GLM/StepFun review
  workflow, and agent instructions.
