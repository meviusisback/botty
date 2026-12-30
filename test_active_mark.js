// Host-side contrast tests for ActiveMark.js ink helpers.
// Run: node test_active_mark.js   (pure JS, no Qt needed)
const fs = require('fs');
const vm = require('vm');

// ActiveMark.js is a QML library; the .pragma line is not valid host JS.
const src = fs.readFileSync(__dirname + '/ActiveMark.js', 'utf8')
  .replace(/^\s*\.pragma\s+library\s*$/m, '');
const sandbox = {
  Qt: {
    rgba: function (r, g, b, a) {
      return { r: r, g: g, b: b, a: a === undefined ? 1 : a };
    },
  },
};
vm.createContext(sandbox);
vm.runInContext(src, sandbox);

const derive = sandbox.derive;
const mute = sandbox.mute;
const accentInk = sandbox.accentInk;
const inkOn = sandbox.inkOn;
const contrastRatio = sandbox.contrastRatio;
const luminance = sandbox.luminance;

let failures = 0;
function check(name, condition, detail) {
  if (condition) {
    console.log('ok   ' + name);
    return;
  }
  failures++;
  console.log('FAIL ' + name + (detail ? ' — ' + detail : ''));
}

function color(hex) {
  const s = String(hex || '').replace(/^#/, '');
  const full = s.length === 3 ? s.split('').map(function (c) { return c + c; }).join('') : s;
  return {
    r: parseInt(full.slice(0, 2), 16) / 255,
    g: parseInt(full.slice(2, 4), 16) / 255,
    b: parseInt(full.slice(4, 6), 16) / 255,
    a: 1,
  };
}

function mix(a, b, t) {
  return {
    r: a.r + (b.r - a.r) * t,
    g: a.g + (b.g - a.g) * t,
    b: a.b + (b.b - a.b) * t,
    a: 1,
  };
}

function ratio(a, b) {
  return contrastRatio(a, b);
}

function fmt(n) {
  return Number(n).toFixed(2);
}

// Real Omarchy palettes: one dark, two light, with very different accents.
const PALETTES = [
  { name: 'nord (dark)', accent: '#88c0d0', foreground: '#e5e9f0', background: '#2e3440' },
  { name: 'catppuccin latte (light)', accent: '#1e66f5', foreground: '#4c4f69', background: '#eff1f5' },
  { name: 'flexoki light', accent: '#205ea6', foreground: '#100f0f', background: '#fffcf0' },
];

check('black on white is 21:1', Math.abs(ratio(color('#000000'), color('#ffffff')) - 21) < 0.01);
check('luminance white is 1', Math.abs(luminance(color('#ffffff')) - 1) < 0.001);

PALETTES.forEach(function (p) {
  const accent = color(p.accent);
  const foreground = color(p.foreground);
  const background = color(p.background);
  const composerFocus = mix(background, foreground, 0.065);
  const pillSurface = mix(composerFocus, accent, 0.15);

  const activeInk = accentInk(accent, foreground, background, pillSurface, 4.5);
  const activeRatio = ratio(activeInk, pillSurface);
  check(p.name + ': active pill ink >= 4.5:1', activeRatio >= 4.5,
    'got ' + fmt(activeRatio) + ':1');

  const mutedLabel = mute(foreground, composerFocus, 4.5);
  const mutedLabelRatio = ratio(mutedLabel, composerFocus);
  check(p.name + ': muted label ink >= 4.5:1', mutedLabelRatio >= 4.5,
    'got ' + fmt(mutedLabelRatio) + ':1');

  const mutedIcon = mute(foreground, composerFocus, 3.0);
  const mutedIconRatio = ratio(mutedIcon, composerFocus);
  check(p.name + ': muted icon ink >= 3:1', mutedIconRatio >= 3.0,
    'got ' + fmt(mutedIconRatio) + ':1');
  check(p.name + ': muted label is quieter than full ink',
    mutedLabelRatio <= ratio(foreground, composerFocus) + 0.001);

  const sendInk = inkOn(accent, foreground, background, 4.5);
  const sendRatio = ratio(sendInk, accent);
  check(p.name + ': send icon ink >= 4.5:1 on accent', sendRatio >= 4.5,
    'got ' + fmt(sendRatio) + ':1');

  const derived = derive(accent, foreground, background);
  check(p.name + ': derive keeps the accent legible on its background',
    ratio(derived, background) >= 4.5, 'got ' + fmt(ratio(derived, background)) + ':1');
});

// Any accent — including a mid-grey where neither palette ink clears the floor
// on its own — must still yield a 4.5:1 glyph by walking to the endpoint.
(function () {
  const foreground = color('#e5e9f0');
  const background = color('#2e3440');
  let worst = Infinity;
  let okay = true;
  for (let step = 0; step <= 20; step++) {
    const v = step / 20;
    const fill = { r: v, g: v, b: v, a: 1 };
    const ink = inkOn(fill, foreground, background, 4.5);
    const r = ratio(ink, fill);
    if (r < worst) worst = r;
    if (r < 4.5 - 1e-9) okay = false;
  }
  check('inkOn clears 4.5:1 across the full greyscale fill range', okay,
    'worst ' + fmt(worst) + ':1');
})();

// The palette ink that already clears the floor is returned unchanged.
(function () {
  const foreground = color('#e5e9f0');
  const background = color('#2e3440');
  const onDark = inkOn(background, foreground, background, 4.5);
  check('inkOn keeps the palette ink when it already clears the floor',
    ratio(onDark, background) >= 4.5);
  const alreadyLow = mute(foreground, background, 30);
  check('mute leaves ink alone when it cannot reach the floor',
    ratio(alreadyLow, background) === ratio(foreground, background));
})();

process.exit(failures ? 1 : 0);
