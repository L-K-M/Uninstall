# Uninstall

> [!IMPORTANT]
> LLM disclosure: This codebase was written with substantial help from large language models: AI coding agents working from the [`AGENTS.md`](AGENTS.md) brief in this repo.

**Latest release:** v<!-- version -->1.0.0<!-- /version --> · [Download](https://github.com/L-K-M/Uninstall/releases/latest)

Uninstall is a native macOS app for reviewing installed apps and moving them to the Trash. Sort by total size or last opened. Click an app’s row to inspect its related files, or check several apps and choose **Review Batch**. The confirmation sheet lists every path selected to move. After you confirm, Uninstall asks any running apps in the selection to quit. macOS asks for administrator access once per removal if any selected app bundles require it.

## Run locally

Open `Uninstall.xcodeproj` in Xcode and run the **Uninstall** scheme on your Mac, or build it with `scripts/build.sh`. Requires macOS 14 or later. Run the scheme’s tests with **Product → Test**. `scripts/release.sh` cuts a version tag whose CI build publishes the unsigned macOS zip and DMG.

## Research an app

Select an app to look up its bundle ID in the Mac App Store and check Homebrew if needed. If the catalogs don’t supply a description, choose **What is this?** to ask your selected AI provider to search the web. Descriptions and source links appear in the details pane. Uninstall remembers the lookup for each app and reuses the result until you quit.

Choose **OpenAI** or **Venice** in **Uninstall → Settings** and add an API key for that provider to enable the AI fallback. Each key is stored separately in your macOS Keychain. AI requests send the selected app’s name and bundle ID when available, and API usage may be billed to your account.

## What it measures

Uninstall scans `/Applications`, `~/Applications`, and `/System/Applications`, including apps in subfolders. It uses Spotlight’s last-used date and locally stores launch dates for installed apps it sees running. Apps with neither date show **Unknown**. Choose **Hide Used in Last 6 Months** from the app filter to hide recent and currently running apps. Apps with an unknown last-opened date stay visible unless they are running.

The size column estimates allocated disk space for the app bundle and related files identified by bundle ID in the current user’s Library. For protected apps, Uninstall measures the app bundle. Choose **Scan Including App Containers** in the scan menu to measure those folders for removable apps. macOS may prompt for access. Inaccessible files are marked as unavailable, and incomplete totals are shown as lower bounds.

Complete cache and log measurements are preselected. Other locations, including preferences, application support, containers, launch agents, preference panes, plug-ins, Quick Look generators, and diagnostics, are opt-in. Uninstall excludes group containers and disables related-file removal when discovery is incomplete or another scanned copy shares the bundle ID. Copies elsewhere may share those files too. Uninstall shows a vendor uninstaller when it finds a matching one alongside or inside the app.

Use **Removal History** to put back items whose Trash location and file identity could be verified. Existing files at the original path are left in place. You can also use Finder to inspect the Trash. Disk space remains in use until the Trash is emptied, and the amount recovered can differ from the estimate.

## License

Uninstall's own code is released into the public domain under the [Unlicense](LICENSE). The app bundles no third-party code, so its artifacts ship no third-party notices.
