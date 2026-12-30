.pragma library

// Active mark colour for a bar widget.
//
// The theme accent is chosen against the theme's own background (theme
// colors.toml), not against the bar it is drawn on, so on a clear or glassy bar
// it can sit within a hair of the surface — Frost's #9bb0c2 over a pale #8a9bab
// strip is 1.28:1, the shown state being the invisible one. The bar ink is the
// one bar colour adapted to what the bar is drawn over (Ui/PluginBarApi.qml:15).
// So the mark keeps the accent's hue and walks it toward the ink until it holds
// the contrast floor on the surface it is actually drawn on.

// The floor a state colour has to hold where it is drawn.
var CONTRAST_FLOOR = 4.5
// Steps from accent to ink. Twenty is finer than the eye reads on a bar slot.
var MIX_STEPS = 20

// WCAG relative luminance, the same formula omarchy-bar-text-color picks the
// clear-bar ink with, so the two agree on what "legible" means.
function channel(value) {
  var c = Number(value)
  if (!isFinite(c)) return 0
  return c <= 0.03928 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4)
}

function luminance(color) {
  if (!color) return 0
  return 0.2126 * channel(color.r) + 0.7152 * channel(color.g) + 0.0722 * channel(color.b)
}

function contrastRatio(a, b) {
  var la = luminance(a)
  var lb = luminance(b)
  return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05)
}

function mix(a, b, t) {
  return Qt.rgba(a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t, a.a + (b.a - a.a) * t)
}

// `surface` is the colour behind the slot. A surface with an alpha below 1 is
// not a surface at all: a clear bar draws over the wallpaper and a glassy one
// blends with it, and the facade exposes neither, so no mix can be checked
// against what is really there. The ink is then the answer — it is the colour
// the shell adapted to that surface — and the caller carries the state with a
// shape as well, never by colour alone.
function derive(accent, ink, surface) {
  if (!accent || !ink || !surface || surface.a < 1) return ink
  for (var step = 0; step <= MIX_STEPS; step++) {
    var candidate = mix(accent, ink, step / MIX_STEPS)
    if (contrastRatio(candidate, surface) >= CONTRAST_FLOOR) return candidate
  }
  // Unreachable on a bar the theme draws itself: the walk ends at the ink,
  // which the theme already pairs with its own background.
  return ink
}

// The quietest ink that still holds `floor` on `surface`: the palette ink
// mixed toward the surface as far as the floor allows. Resting ghost labels
// and placeholders recede this way instead of via a fixed alpha, which would
// fall below 4.5:1 on light themes.
function mute(ink, surface, floor) {
  var need = floor || CONTRAST_FLOOR
  if (!ink || !surface || surface.a < 1) return ink
  if (contrastRatio(ink, surface) < need) return ink
  var best = ink
  for (var step = 1; step <= MIX_STEPS; step++) {
    var candidate = mix(ink, surface, step / MIX_STEPS)
    if (contrastRatio(candidate, surface) < need) break
    best = candidate
  }
  return best
}

// An accent-hued ink that holds `floor` on `surface` (an accent-tinted card).
// Falls back to `inkOn` when the theme cannot keep the accent hue legible.
function accentInk(accent, foreground, background, surface, floor) {
  var need = floor || CONTRAST_FLOOR
  if (!accent || !surface || surface.a < 1) return foreground
  var tinted = derive(accent, foreground, surface)
  if (tinted && contrastRatio(tinted, surface) >= need) return tinted
  return inkOn(surface, foreground, background, need)
}

// Ink for a solid filled control (the Send button). The palette foreground
// and background are already paired with the theme, so the higher-contrast
// one wins; if neither clears the floor, it walks away from the fill to the
// black or white endpoint — one of which always clears 4.5:1 — so the glyph
// stays legible on any accent, light or dark.
function inkOn(fill, foreground, background, floor) {
  var need = floor || CONTRAST_FLOOR
  if (!fill) return foreground || background
  var ink = foreground
  var other = background
  if (!ink || (other && contrastRatio(other, fill) > contrastRatio(ink, fill))) {
    var swap = ink
    ink = other
    other = swap
  }
  if (!ink) return fill
  if (contrastRatio(ink, fill) >= need) return ink
  // Walk toward whichever endpoint holds more contrast on this fill. One of
  // black or white always clears 4.5:1, so the walk must reach the floor.
  var white = Qt.rgba(1, 1, 1, 1)
  var black = Qt.rgba(0, 0, 0, 1)
  var toward = contrastRatio(white, fill) >= contrastRatio(black, fill) ? white : black
  for (var step = 1; step <= MIX_STEPS; step++) {
    var candidate = mix(ink, toward, step / MIX_STEPS)
    if (contrastRatio(candidate, fill) >= need) return candidate
  }
  return toward
}
