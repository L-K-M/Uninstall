# Uninstall: making removal delicious

Uninstall lists installed apps. It measures each app bundle, and it also measures files in `~/Library` that share the app's bundle ID: caches, logs, preferences, saved state, website data, launch agents, plug-ins, Application Support and containers. It checks that each file's identity hasn't changed and then moves the selected items to the Trash, where they can be put back. Most of this is ordinary list work. Three parts are not: you find out how far an app has spread, you choose which of those files leave with it, and you see that the move happened and can be undone.

## Concept 1: Uproot

**Inspiration.** An app is never one file. The scanner finds the places it has rooted itself in `~/Library`, and the category model already ranks those places by risk. Caches regenerate. Application Support may hold documents.

**Before.** Selecting an app plants its real icon on a ground line. Below the line is a soil cross-section with four strata ordered by risk: *Caches & logs*, *Settings*, *Integrations*, *Your data*. Each related item is a root that ends in its stratum. Thickness follows allocated size on a log scale, from 1.5 pt at 10 KB to 11 pt at 1 GB, and depth shows risk. Roots that will move are solid ivory with a filled tip. Roots that will stay are dashed and dim with an open ring. Click a root to switch it. When a measurement arrives, the roots grow in over 280 ms, so you can watch the scan find things.

**During.** Grab the icon (open-hand cursor) and drag upward. The icon lags behind the pointer while the roots take strain. Partway up, the roots you left unchosen snip loose and retract into the soil. The soil gives after 52 to 72 pt of travel, depending on how much comes with the app, and the app trembles over the last fifth. Chosen roots pop out from shallowest to deepest, at most 45 ms apart and within 400 ms in total. Each one plays a pop pitched to its size and throws a puff of soil, and a Force Touch trackpad adds a detent. Release, and the app hangs above its hole with its roots dangling. A manifest lists every path that will move and every path that stays.

**After.** Return confirms. The app arcs to the bin and waits at the lid until the move reports back. If the move fails, the bin spits the app out and it replants. If it succeeds, the hole remains, and the roots you kept are still visible in the soil. A file that couldn't be moved is drawn back among them. Put Back on the receipt replants the app.

**The detail.** System apps are set in concrete. Try to pull Safari and it shudders and refuses.

**Everyday use.** ⌘⌫ runs the same pull automatically in about half a second. Escape, or dropping the app back into its hole, replants it. The table, search, sort and batch removal stay as they are.

## Concept 2: Dust

**Inspiration.** Time is the app's most human signal. It combines Spotlight's last-used date with launches it sees for itself, and the apps you forgot about are the reason people open an uninstaller.

**Before.** The list becomes a wall of icon tiles sized by footprint (area grows with the square root of bytes), so Xcode is a slab and a 4 MB utility is a chip. Dust builds with the months since an app was last opened. A procedural grain layer starts below one month and saturates at 24 months, and color drains in step. Apps with no known date get a faint question mark instead of dust, so the app never invents neglect.

**During.** The cursor leaves a clean streak through the dust. The streak settles back over two seconds and reveals "Last opened 14 months ago." Hold Option and drag to paint a broom stroke. Dusty tiles under the stroke slide into a dustpan tray, which becomes the batch selection. Each tile clicks as it lands, and the pan reads "6 apps · 23.4 GB · Review". A clean tile resists with a 4 pt bounce unless you sweep it twice.

**After.** The review lists every path. Confirmed apps tip from the pan into the Trash, and their tiles leave gaps that close up over 300 ms.

**The detail.** Launch an app while Uninstall is open and its tile shakes off its dust, driven by the launch notifications the app already observes.

**Everyday use.** The wall is a "Forgotten" lens, ⌘1 returns to the table, and sorting still works.

## Concept 3: Moving Day

**Inspiration.** Nothing is destroyed. Uninstall moves items to the Trash, records verified Trash locations, and can put them back. The space isn't reclaimed until the Trash is emptied. That is a house move.

**Before.** Next to the selected app is a flat-packed cardboard box. Its related items sit on the floor as labelled parcels sized by footprint.

**During.** Click a parcel, or drag it, and it drops into the box with a dull thump. A thermal-paper packing slip prints a new line with the exact path and size. Parcels that stay on the floor are marked "stays." Press ⌘⌫ to fold the flaps (two 120 ms rotations), run the tape (a 300 ms zip) and stamp a total on the slip.

**After.** The sealed box slides down into a storeroom at the bottom of the window, which stands for the Trash. Boxes stack there, and the stack's height shows space still in use. Double-click a box to open it and put items back, each verified against its recorded identity. If an item changed, its box shows a torn corner.

**The detail.** The storeroom holds last month's boxes behind an "Empty Trash" door that states how much space you would get back.

**Everyday use.** The slip replaces the review sheet, and the boxes replace the history window.

## Committed concept: Uproot

I chose Uproot. It acts out the thing that makes an uninstaller worth having over dragging an app to the Trash: finding what the app left behind and choosing what goes with it. It is also specific to this codebase, because each model state already has a physical meaning:

- `selectedByDefault`: shallow roots that start out chosen
- `requiresExplicitSelection`: a knotted root that you have to pick yourself
- `needsContainerScan`: a root that ends in unmeasured stone
- `hasOtherInstallations`: roots shared with another copy and locked
- `isProtected`: concrete
- running: the app quits on confirm
- a failed move: the bin spits the app back

The gesture is the review. You can't pull an app without seeing exactly what comes with it, and the manifest is built from the same removal plan that the model confirms.

The other two lost for specific reasons. Dust is a strong lens, but it is mostly a visualization, and its broom competes with a table that already handles batch selection well. Moving Day is the most honest metaphor, but packing takes more steps than the task needs by the hundredth use.

The prototype keeps the existing safety model. The table and batch sheet are unchanged. The detail pane becomes the soil bed. The drag, ⌘⌫, Return and Escape all lead through the same `prepareRemoval` and `confirmRemoval` calls.

## What I deliberately did not do

- **No "space freed" celebration.** Space stays in use until the Trash is emptied, so the receipt still says that.
- **No garden kitsch.** There's no grass, no flowers, no worms and no sky. The soil is a diagrammatic cross-section in a tonal ramp, and its labels stay literal ("Caches & logs", not "Topsoil").
- **No changes to the safety code.** Scanning, identity checks, quitting, authorization and the Trash move are untouched. The prototype only calls existing model functions.
- **Dragging isn't required.** ⌘⌫, Return, Escape, the All/Defaults/None buttons and VoiceOver actions all work without it.
- **No sound against the user's wishes.** Effects are synthesized in code, kept quiet, follow the system's "Play user interface sound effects" setting, and can be turned off with a menu toggle.
- **No new surfaces.** Batch review, history and settings keep their current, plain form, so the pull gets the attention.

## Since then: Dust, built as a lens

Dust is now built as well, as the Forgotten wall (⌘2) beside the list rather than in place of it. Its pan is the list's batch selection, so the broom only changes which apps are checked; review and removal go through the same batch sheet as before. Building it settled two details the sketch left open. An app with no known date counts as recently used, so the broom never sweeps it on the first pass. And on a Mac where Spotlight is off, most dates are unknown: the wall then shows mostly question marks, which is accurate, not broken.
