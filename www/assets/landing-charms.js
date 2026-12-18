import { flightPoints } from './objects-orbit-flight.js';

const stage = document.querySelector('.hero-charms');
const phone = document.querySelector('.demo .device');
const reduce = matchMedia('(prefers-reduced-motion: reduce)');
const clamp = (v, min, max) => Math.max(min, Math.min(max, v));
const ru = document.documentElement.lang === 'ru';

// The shared atlas uses the display order in objects.js: four columns, three
// idle rows followed by the corresponding three rows of activated poses.
const charms = [
  ['plane',      'Seaplane: fly',               'Гидросамолёт: полёт'],
  ['suitcase',   'Suitcase: open or close',     'Чемодан: открыть или закрыть', true],
  ['passport',   'Passport: open or close',     'Паспорт: открыть или закрыть', true],
  ['camera',     'Camera: take a picture',      'Камера: сделать снимок'],
  ['compass',    'Compass: spin the needle',    'Компас: повернуть стрелку'],
  ['map',        'Map: fold or unfold',         'Карта: сложить или развернуть', true],
  ['globe',      'Globe: spin',                 'Глобус: вращать'],
  ['ticket',     'Boarding pass: tear or join', 'Посадочный талон: отделить или вернуть отрывную часть', true],
  ['postcard',   'Postcard: turn over',         'Открытка: перевернуть', true],
  ['binoculars', 'Binoculars: open or close',   'Бинокль: открыть или закрыть', true],
  ['tower',      'Eiffel Tower: light up',      'Эйфелева башня: включить подсветку', true],
  ['icecream',   'Ice cream: bounce',           'Мороженое: подпрыгнуть'],
];
const left = ['plane', 'passport', 'compass', 'postcard', 'tower', 'icecream'];
const right = ['suitcase', 'camera', 'map', 'globe', 'ticket', 'binoculars'];
const offsets = [0, 5, -2, 4, 0, 6];
const current = new WeakMap();
const buttons = new Map();

if (ru) stage.setAttribute('aria-label', 'Интерактивные сувениры из путешествий');

function run(button, art, frames, options) {
  current.get(button)?.cancel();
  const animation = art.animate(frames, options);
  current.set(button, animation);
  return animation;
}

function point(el, stageRect) {
  const b = el.getBoundingClientRect();
  return {
    x: b.x + b.width / 2 - stageRect.x,
    y: b.y + b.height / 2 - stageRect.y,
    r: (el.querySelector('.hero-charm-art')?.offsetWidth || b.width) / 2,
  };
}

function fly(button, art) {
  const s = stage.getBoundingClientRect();
  const p = phone.getBoundingClientRect();
  const home = point(button, s);
  const route = flightPoints(home, { x: p.x - s.x, y: p.y - s.y, w: p.width, h: p.height },
    s.width, s.height, [...buttons.values()].filter(b => b !== button).map(b => point(b, s)));
  const frames = route.map(({ x, y, bank }) => ({
    transform: `translate(${(x - home.x).toFixed(2)}px, ${(y - home.y).toFixed(2)}px) rotate(${bank}rad)`,
  }));
  const animation = run(button, art, frames, { duration: 1500 });
  button.dataset.flight = '';
  const finish = () => { if (current.get(button) === animation) delete button.dataset.flight; };
  animation.onfinish = finish;
  animation.oncancel = finish;
}

function activate(id, button, art) {
  const toggle = button.hasAttribute('aria-pressed');
  if (toggle) button.setAttribute('aria-pressed', String(button.getAttribute('aria-pressed') !== 'true'));
  if (reduce.matches) {
    if (!toggle) {
      button.dataset.feedback = '';
      clearTimeout(Number(button.dataset.feedbackTimer));
      button.dataset.feedbackTimer = String(setTimeout(() => { delete button.dataset.feedback; }, 220));
    }
    return;
  }
  if (id === 'plane') { fly(button, art); return; }
  if (id === 'camera') {
    button.dataset.flash = '';
    clearTimeout(Number(button.dataset.flashTimer));
    button.dataset.flashTimer = String(setTimeout(() => { delete button.dataset.flash; }, 165));
  }
  const move = id === 'globe' ? 'perspective(75px) rotateY(180deg) scale(1.13)'
    : id === 'compass' ? 'rotate(180deg) scale(1.08)'
    : id === 'icecream' ? 'translateY(-8px) rotate(9deg) scale(1.1)'
    : 'perspective(86px) rotateY(-14deg) translateY(-2px) scale(1.08)';
  run(button, art, [{ transform: 'none' }, { transform: move }, {
    transform: id === 'compass' ? 'rotate(360deg)' : id === 'globe' ? 'rotateY(360deg)' : 'none',
  }], { duration: id === 'compass' || id === 'globe' ? 650 : 330, easing: 'ease-in-out' });
}

function layout() {
  const b = stage.getBoundingClientRect();
  const p = phone.getBoundingClientRect();
  const plane = buttons.get('plane');
  if (plane?.hasAttribute('data-flight')) current.get(plane)?.cancel();
  if (!b.height || !p.height) return;
  const leftEdge = p.left - b.left, rightEdge = p.right - b.left;
  const mobile = b.width <= 860;
  const hit = Math.max(24, Math.min(mobile ? 44 : 62, p.height / 6,
    leftEdge - 8, b.width - rightEdge - 8));
  const radius = hit / 2;
  const startY = p.top - b.top + radius;
  const height = Math.max(0, p.height - hit);
  for (let row = 0; row < 6; row++) {
    for (const [list, side, edge] of [[left, -1, leftEdge], [right, 1, rightEdge]]) {
      const button = buttons.get(list[row]);
      const gap = (mobile ? 5 : 13) + offsets[(row + (side === 1 ? 2 : 0)) % 6];
      const x = clamp(edge + side * (radius + gap), radius + 6, b.width - radius - 6);
      const y = startY + height * row / 5;
      const scale = button.dataset.charm === 'plane' || button.dataset.charm === 'passport' ? .90 : .82;
      button.style.left = `${x}px`;
      button.style.top = `${y}px`;
      button.style.setProperty('--hit', `${hit}px`);
      button.style.setProperty('--art', `${hit * scale}px`);
    }
  }
}

async function init() {
  // Delay exposing interactive controls until the art can paint. If the
  // optional art fails, the original phone experience is still complete.
  const atlas = new Image();
  atlas.src = new URL('./objects-pocket-stills.webp?v=charms1', import.meta.url).href;
  try { await atlas.decode(); } catch { return; }
  for (const [i, [id, label, translated, toggle]] of charms.entries()) {
    const button = document.createElement('button');
    button.type = 'button';
    button.className = 'hero-charm';
    button.dataset.charm = id;
    button.title = ru ? translated : label;
    button.setAttribute('aria-label', button.title);
    if (toggle) button.setAttribute('aria-pressed', 'false');
    const art = document.createElement('span');
    art.className = 'hero-charm-art';
    art.setAttribute('aria-hidden', 'true');
    art.style.setProperty('--atlas-x', `${i % 4 * 100 / 3}%`);
    art.style.setProperty('--atlas-y', `${Math.floor(i / 4) * 20}%`);
    art.style.setProperty('--atlas-open', `${(Math.floor(i / 4) + 3) * 20}%`);
    button.append(art);
    button.addEventListener('click', () => activate(id, button, art));
    buttons.set(id, button);
  }
  for (let row = 0; row < 6; row++) stage.append(buttons.get(left[row]), buttons.get(right[row]));
  stage.hidden = false;
  layout();
  const resize = new ResizeObserver(layout);
  resize.observe(stage);
  resize.observe(phone);
  reduce.addEventListener('change', () => {
    if (reduce.matches) for (const button of buttons.values()) current.get(button)?.cancel();
  });
}

void init();
