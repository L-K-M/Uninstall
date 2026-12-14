# Uninstall

> [!IMPORTANT]
> LLM disclosure: This codebase was written with substantial help from large language models: AI coding agents working from the [`AGENTS.md`](AGENTS.md) brief in this repo.

**Latest release:** v<!-- version -->1.0.0<!-- /version --> · [Download](https://github.com/L-K-M/Uninstall/releases/latest)

Uninstall is a native macOS app for reviewing installed apps and moving them to the Trash. Sort by total size or last opened. Click an app’s row to inspect its related files, or check several apps and choose **Review Batch**. The confirmation sheet lists every path selected to move. After you confirm, Uninstall asks any running apps in the selection to quit. macOS asks for administrator access once per removal if any selected app bundles require it.

## Pull an app out

Select an app to see it planted above its related files. Each file in your Library that shares the app’s bundle ID is a root, at a depth that shows how safe it is to remove: caches and logs near the surface, settings and integrations below, your own data at the bottom. Solid roots move with the app and dashed ones stay. Click a root to change it, or use **All**, **Defaults** and **None**. Drag the icon up, or press **⌘⌫**, to lift the app out and list every path that moves and every path that stays. Press **Return** or drop the app on the bin to move it to the Trash. Press **Escape** or drop it back in its hole to keep it. Apps that are part of macOS stay set in place. Turn the effects’ sounds off with **View → Sound Effects**.

## The Forgotten wall

Choose **View → as Forgotten Wall** (**⌘2**) to see every app as a tile sized by its footprint and dusted by the time since it was last opened. Dust starts after a month and is thickest at two years. An app with no known last-opened date shows a question mark instead, and a running app is always clean. Hover over a tile to wipe a streak through the dust and read when it was last opened.

Hold **Option** and drag across the wall to sweep dusty apps into the pan. An app opened within the last month, running now, or with no known date resists the first pass: sweep it again within a few seconds to add it. You can also select a tile and press **Space**, or **⌘-click** it. The pan holds the same batch selection as the list’s checkboxes: choose **Review** to see every path before anything moves. Search, the filter and every sort apply to the wall as well. **⌘1** returns to the list.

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
