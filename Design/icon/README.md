# Oxtun icon and brand mark

## Concept

**The bore.** A tunnel seen from its mouth: six shells step down and curl away
along a logarithmic spiral, so the tunnel is also the inside of an ox horn. The
orange point at the far end is the glowing leading-edge dot of the app's
throughput graph. One idea, two colours (the graph's download blue and upload
orange) on the dark instrument body. It keeps a silhouette at small sizes (a
blue crescent with an orange point) and it is none of the VPN stock images.

## Files

| Path | What it is |
| --- | --- |
| `App/AppIcon.icon` | The app icon: a layered Icon Composer document (JSON + SVG layers). The system draws every size and its dark, tinted and clear appearances from it. |
| `brand/mark.svg`, `mark-on-light.svg`, `mark-mono.svg` | The mark alone: for dark grounds, for light grounds, one colour (`currentColor`). |
| `brand/lockup.svg`, `lockup-on-light.svg` | Mark and name. The name is the system font, semibold, converted to outlines. |
| `brand/favicon.svg` | Three-shell mark on the body. |
| `brand/social-card.svg` | 1200 x 630 background; the left two thirds are clear for a headline. |

## Colour

| Role | Value |
| --- | --- |
| Body, top to bottom | `#232B3A` to `#0B0E14` |
| Shells 1 to 6 (each top to bottom) | `#A6D0FF`/`#7DB8FF`, `#5CA2FF`/`#3D8BFF`, `#2F74E4`/`#2463C9`, `#1B4CA6`/`#173F8A`, `#10306E`/`#0E2554`, `#0A1C42`/`#081530` |
| Signal | `#FFC65A` to `#FF9F0A`, glow `#FF9F0A` at 50 % fading out inside shell 6 |
| On light grounds | the same ramp moved one step darker, starting at `#5CA2FF` |

`AccentColor` in the app catalog is unchanged: `#246BD6` light and `#589EFF`
dark already sit on this ramp.

## Construction

Canvas 1024 x 1024, layers square and unmasked; the system applies the icon
shape, the glass edges and the shadows.

- Shell 1 is a circle of radius 340 at the centre (512, 512).
- Each next shell has 0.73 of the radius, and its centre moves so that it sits
  3.5 % of the outer radius inside the outer rim. The direction of that move
  starts at -35 degrees and turns 38 degrees per step.
- Each shell is a ring: its own disc minus the next one. The widest is the top
  layer, so system shadows fall into the bore instead of under raised discs.
- The signal is a disc of radius 30 at the centre of shell 6.
- Groups, top to bottom: mouth (shell 1), throat (2), bore (3, 4), end
  (signal, glow, 5, 6). Glass is on for everything except the glow.
- In the tinted appearances the hue is discarded, so the shells are respecified
  as a grey ramp (0.92 down to 0.18), the signal as white, and the glow is
  hidden: the system tint then keeps the steps and the signal apart.
- Favicon: 3 shells, radius 390, ratio 0.62, start -42, turn 50, inset 2 %,
  signal 78.

## Editing

Open `App/AppIcon.icon` in Icon Composer (part of Xcode). XcodeGen picks it up
as a resource; there is no generated bitmap set.

## Menu bar

No custom glyphs. Candidates drawn from the mark were compared with SF Symbols
at 1x and 2x on light and dark bars and were not clearly better at 16 to 18 pt, so their sources were removed.

## Rejected

- Horns and ring (runner-up): reads as an ox at once, but as a flat pictogram on a tile, and close to a zodiac sign.
- Throughput curve threading a ring: three ideas in one, a generic activity gauge, mush at 16 px.
- "ox" monogram as corridor perspective: reads as a close button or a propeller.
- Link light: a glossy blue orb, no identity.
- Concentric aperture: a target, and moiré at small sizes.
