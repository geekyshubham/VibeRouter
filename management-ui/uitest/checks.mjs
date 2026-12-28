/* ============================================================================
   checks — measurements that run inside the page: page.evaluate(lowContrast).
   Each returns a list of problems, empty when all is well.
   ========================================================================== */

/** Text whose contrast with what is behind it is under 4.5:1 (3:1 when large). */
export const lowContrast = () => {
  const canvas = document.createElement('canvas').getContext('2d', { willReadFrequently: true });
  const rgba = (color) => {
    canvas.clearRect(0, 0, 1, 1);
    canvas.fillStyle = color;
    canvas.fillRect(0, 0, 1, 1);
    const [r, g, b, a] = canvas.getImageData(0, 0, 1, 1).data;
    return [r, g, b, a / 255];
  };
  const over = (top, under) => [0, 1, 2].map((i) => top[i] * top[3] + under[i] * (1 - top[3]));
  const light = (c) => {
    const [r, g, b] = c.map((v) => ((v /= 255) <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4));
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  };
  const bad = [];
  const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  while (walker.nextNode()) {
    const el = walker.currentNode.parentElement;
    const text = walker.currentNode.textContent.trim();
    if (!text || el.closest(':disabled, [aria-disabled="true"], .sr-only, .skip-link, script, style') || !el.checkVisibility()) continue;
    const layers = [];
    let opacity = 1;
    for (let e = el; e; e = e.parentElement) {
      layers.push(rgba(getComputedStyle(e).backgroundColor));
      opacity *= Number(getComputedStyle(e).opacity);
    }
    const back = layers.reverse().reduce((under, layer) => over(layer, under), [255, 255, 255]);
    const ink = rgba(el.closest('svg') ? getComputedStyle(el).fill : getComputedStyle(el).color);
    const front = over([ink[0], ink[1], ink[2], ink[3] * opacity], back);
    const [hi, lo] = [light(front), light(back)].sort((a, b) => b - a);
    const size = parseFloat(getComputedStyle(el).fontSize);
    const ratio = (hi + 0.05) / (lo + 0.05);
    if (ratio < (size >= 24 ? 3 : 4.5)) bad.push(`${ratio.toFixed(2)} "${text.slice(0, 40)}" (${el.getAttribute('class') || el.tagName})`);
  }
  return [...new Set(bad)];
};

/** Controls and text that stick out of the window or of their panel. */
export const overflow = () => {
  const wide = document.documentElement.scrollWidth > innerWidth ? [`page is ${document.documentElement.scrollWidth}px wide`] : [];
  const out = [...document.querySelectorAll(':is(.view, .sheet, .sbar, .topbar, .tabbar, .popover) :is(button, input, select, a, .pill)')].filter((e) => {
    if (!e.checkVisibility({ visibilityProperty: true })) return false;
    // What scrolls sideways on purpose, such as filters on a phone.
    if (e.closest('.filters, .chart-table')) return false;
    const box = e.getBoundingClientRect();
    const panel = e.closest('.glass, .sheet, .popover')?.getBoundingClientRect() ?? { left: 0, right: innerWidth };
    return box.right > panel.right + 1 || box.left < panel.left - 1;
  });
  return [...wide, ...out.map((e) => `${e.tagName} ${e.getAttribute('aria-label') ?? e.textContent.trim().slice(0, 40)}`)];
};

/** The rules of the look that a stylesheet can break without anyone noticing. */
export const offStyle = () => {
  const bad = [];
  const name = (e) => `${e.tagName.toLowerCase()}.${e.getAttribute('class') ?? ''}`;
  for (const e of document.querySelectorAll('body *')) {
    if (!e.checkVisibility() || e.closest('script, style')) continue;
    const css = getComputedStyle(e);
    if (e.tagName === 'svg' && e.getAttribute('viewBox') === '0 0 24 24') {
      const box = e.getBoundingClientRect();
      const size = Math.round(e.width.baseVal.value);
      if (![16, 20].includes(size)) bad.push(`icon of ${size}px in ${name(e.parentElement)}`);
      const drawn = (parseFloat(css.strokeWidth) * size) / 24;
      if (Math.abs(drawn - 1.5) > 0.01) bad.push(`icon stroke of ${drawn}px in ${name(e.parentElement)}`);
      // A spinning icon has a wider box; a squeezed one is narrower than it asks for.
      if (box.width < size - 0.5) bad.push(`icon squeezed to ${box.width}px in ${name(e.parentElement)}`);
    }
    if (css.textTransform === 'uppercase') bad.push(`uppercase: ${name(e)}`);
    if (/gradient/.test(css.backgroundImage)) bad.push(`gradient: ${name(e)}`);
    if (css.backdropFilter !== 'none' && css.backdropFilter) bad.push(`blur: ${name(e)}`);
    const text = [...e.childNodes].some((n) => n.nodeType === 3 && n.textContent.trim());
    // Letters on a provider tile stand in for a logo.
    if (text && !e.closest('.tile, .sr-only') && parseFloat(css.fontSize) < 12) bad.push(`text of ${css.fontSize}: ${name(e)}`);
    if (text && !e.closest('.sr-only') && Number(css.fontWeight) > 600) bad.push(`weight ${css.fontWeight}: ${name(e)}`);
    if (e.matches('.view .glass') && css.boxShadow !== 'none') bad.push(`shadow on a panel: ${name(e)}`);
  }
  return [...new Set(bad)];
};
