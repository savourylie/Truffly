# Piglet logo with a truffle

## Why
The piglet is well liked, but its gloss highlight, drop shadow and sparkle look dated. The refresh gives it a light hand-drawn feel, puts a truffle on its head and adds a one-color version for the Mac menu bar.

## Goals
- Keep what makes the piglet cute: wide flat face, low wide-set eyes, large snout, tilted head, no mouth.
- Make the truffle recognizable: squat, dark and knobbly, with a marbled cut face.
- Keep the menu bar icon legible at 18 pt in light and dark menu bars.

## Not in scope
- The Windows and Linux shell's app icons, `website/templates` and `website/static`. They still carry the DigUp identity and do not ship as Truffly.
- In-app colors (`Brand` in `Components.swift`).

## Approaches considered
- **Cut paper with a few crayon strokes (picked).** Modern and warm, and stays clear when small.
- **Bold ink outline.** The strongest character, but heavy in the Dock.
- **Crayon texture.** The most hand-drawn, but the texture disappears at small sizes.

For the menu bar, an outlined face with a solid truffle was picked over a solid silhouette, which hides the truffle.

## Design
Approved drafts are in `2027-01-02-piglet-logo/`.

**App icon.** Forest green #7FAE8B field (cream was too close to the face), peach #FFB49E face and a near-black #3B2529 truffle. The truffle replaces the glint. The 16 and 32 px images use `app-icon-small.svg`, without crayon strokes, knobs or veins. The macOS 26 icon has two layers, piglet and truffle.

**Mac menu bar.** A template image, so macOS picks black or white.
- Idle: the full glyph.
- Indexing: the glyph at 35% opacity, filled clockwise to full opacity as today.
- Paused: closed eyes, with the nostrils as pause bars.

**Windows and Linux tray.** Keeps the shared color `tray*.png`, redrawn with the new piglet, because those trays do not recolor icons.

## What changes
- `scripts/truffly-icon.mjs` stays the single source for all artwork. It also writes the new menu bar images.
- `Sources/DigUpApp/StatusMenu.swift` draws the template images. `build.sh` copies them into the app.
- Regenerated: `AppIcon.icon`, `AppIcon.icns`, `tray*`, `docs/logo.png`, `website/pig.svg`.
- Updated: `DESIGN.md`, `Resources/AppIcon/README.md` and the welcome screenshot `docs/truffly-welcome.png`.

## Checks
- Build the app and look at the Dock icon, the Welcome screen and About.
- Look at all three menu bar states in light and dark.
- Run the Swift tests and the shell's tray icon test.

## Left to the builder
Small path adjustments for pixel clarity, and the names of the new menu bar files.
