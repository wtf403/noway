(() => {
  'use strict';

  // The local layout and brand fallback paint without waiting for Google Fonts.
  const font = document.querySelector('#display-font');
  if (font.sheet) font.media = 'all';
  else font.addEventListener('load', () => { font.media = 'all'; }, { once: true });

  const page = document.querySelector('.page');
  const scene = document.querySelector('#scene');
  const video = scene.querySelector('video');
  const pauseButton = scene.querySelector('.stop-button');
  const muteButton = scene.querySelector('.mute-button');
  const layers = [...document.querySelectorAll('.backdrop-layer')];
  const reduce = matchMedia('(prefers-reduced-motion: reduce)');
  const scenes = [
    { src: 'assets/skyline-reflection.mp4', still: 'assets/scene-skyline-reflection.jpg', backdrop: 'assets/lakeside-panorama.webp', accent: '#8bc9c4' },
    { src: 'assets/lakeside-park.mp4', still: 'assets/scene-lakeside-park.jpg', backdrop: 'assets/scene-lakeside-park.jpg', accent: '#9fd07a' },
    { src: 'assets/glass-tower.mp4', still: 'assets/scene-glass-tower.jpg', backdrop: 'assets/scene-glass-tower.jpg', accent: '#a9bdf2' },
    { src: 'assets/warsaw-buildings.mp4', still: 'assets/scene-warsaw-buildings.jpg', backdrop: 'assets/scene-warsaw-buildings.jpg', accent: '#e6b48f' },
  ];
  const copy = {
    en: {
      title: 'Noway — Take the place with you.',
      headline: 'Take the place', headlineEnd: 'with you.',
      lede: 'Your next memory starts here.\nGet Noway for iPhone.',
      art: 'A city skyline reflected in a lake, with leaves overhead',
      scene: 'Interactive travel scene',
      pointerNote: 'Move to look around', touchNote: 'Drag to look around',
      pauseVideo: 'Pause video', playVideo: 'Play video',
      mute: 'Mute video', unmute: 'Unmute video',
      store: 'App Store download coming soon.',
      help: 'Move the pointer or drag anywhere on the page to look around. With the scene focused, use arrow keys to change viewpoint, Home to center, and Space to pause or play the video. You can also tap or click the scene to pause it.',
    },
    ru: {
      title: 'Noway — Возьми момент с собой.',
      headline: 'Возьми момент', headlineEnd: 'с собой.',
      lede: 'Твоё следующее воспоминание начинается здесь.\nСкачай Noway для iPhone.',
      art: 'Город отражается в озере, сверху видны ветви деревьев',
      scene: 'Интерактивная сцена из путешествия',
      pointerNote: 'Двигай курсор', touchNote: 'Проведи в сторону',
      pauseVideo: 'Остановить видео', playVideo: 'Запустить видео',
      mute: 'Выключить звук', unmute: 'Включить звук',
      store: 'Скоро в App Store.',
      help: 'Двигай указатель по странице или проведи пальцем в любом месте страницы, чтобы оглядеться. Когда сцена в фокусе, нажимай стрелки для смены ракурса, Home для возврата в центр и пробел для паузы или запуска видео. Ещё видео можно остановить касанием сцены.',
    },
  };
  const requested = new URLSearchParams(location.search).get('lang')?.toLowerCase();
  const locale = (navigator.language || 'en').toLowerCase();
  const region = locale.match(/-([a-z]{2})(?:-|$)/)?.[1];
  const ruRegions = new Set(['ru', 'by', 'kz', 'kg', 'tj', 'uz', 'am', 'az', 'md', 'ge', 'ua']);
  const lang = requested === 'en' || requested === 'ru' ? requested
    : locale === 'ru' || locale.startsWith('ru-') || ruRegions.has(region) ? 'ru' : 'en';
  const strings = copy[lang];
  document.documentElement.lang = lang;
  document.title = strings.title;
  document.querySelectorAll('[data-i18n]').forEach(el => { el.textContent = strings[el.dataset.i18n]; });
  document.querySelectorAll('[data-label]').forEach(el => {
    const label = strings[el.dataset.label];
    el.setAttribute('aria-label', label);
    if (el.hasAttribute('title')) el.title = label;
  });

  let ready = false;
  let visible = false;
  let paused = false;
  let controlsTimer = 0;

  function showControls(autoHide = true) {
    clearTimeout(controlsTimer);
    scene.classList.add('controls-visible');
    if (autoHide) controlsTimer = setTimeout(hideControls, 2000);
  }

  function hideControls() {
    clearTimeout(controlsTimer);
    scene.classList.remove('controls-visible');
  }
  let muted = true;
  let current = -1;
  let layerOn = 0;
  let motionRequest = 0;
  let frame = 0;
  let queued;
  let view = 0;
  let elevation = 0;
  let driftFrame = 0;
  let touch = null;
  let lastDrag = -1000;
  const unit = n => Math.min(1, Math.max(-1, n));

  function hexToRgb(hex) {
    const value = parseInt(hex.slice(1), 16);
    return [value >> 16 & 255, value >> 8 & 255, value & 255].join(' ');
  }

  function showScene(index) {
    const next = (index + scenes.length) % scenes.length;
    if (next === current) return;
    current = next;
    const item = scenes[next];
    const locations = ['Riverfront', 'Lakeside park', 'Glass tower', 'Warsaw'];
    const caption = document.querySelector('.scene-caption');
    caption.replaceChildren(document.createTextNode(locations[next]));
    const date = document.createElement('span');
    date.className = 'scene-date';
    date.textContent = lang === 'ru' ? '18 декабря 2026' : 'December 18, 2026';
    caption.append(date);
    hideControls();
    document.documentElement.style.setProperty('--accent', item.accent);
    document.documentElement.style.setProperty('--accent-rgb', hexToRgb(item.accent));
    document.querySelector('meta[name="theme-color"]').content = item.accent;
    video.poster = item.still;
    video.src = item.src;
    if (visible && !document.hidden && !paused && !reduce.matches) void syncWater();
    layerOn = 1 - layerOn;
    layers.forEach((layer, i) => layer.classList.toggle('is-on', i === layerOn));
    layers[layerOn].style.backgroundImage = `url("${item.backdrop}")`;
  }

  video.addEventListener('ended', () => {
    if (!paused && !reduce.matches) showScene(current + 1);
  });

  function shift(x, y = 0, follow = false) {
    queued = [unit(x), unit(y), follow];
    if (frame) return;
    frame = requestAnimationFrame(() => {
      frame = 0;
      const [sx, sy, following] = queued;
      scene.classList.toggle('is-following', following);
      page.classList.toggle('is-following', following);
      document.documentElement.style.setProperty('--backdrop-x', (sx * -24).toFixed(2) + 'px');
      document.documentElement.style.setProperty('--backdrop-y', (sy * -12).toFixed(2) + 'px');
      for (const [name, value] of [
        ['--near-x', sx * 14], ['--near-y', sy * 7],
        ['--far-x', sx * 3], ['--far-y', sy * 2],
        ['--water-x', sx * 22], ['--water-y', sy * 10],
      ]) scene.style.setProperty(name, value.toFixed(2) + 'px');

    });
  }

  // Steer back to the default view smoothly after the pointer leaves.
  function driftTo() {
    cancelAnimationFrame(driftFrame);
    const step = () => {
      view *= 0.86;
      elevation *= 0.86;
      shift(view, elevation);
      if (Math.max(Math.abs(view), Math.abs(elevation)) > 0.004) driftFrame = requestAnimationFrame(step);
      else { view = elevation = 0; shift(0, 0); }
    };
    driftFrame = requestAnimationFrame(step);
  }

  async function syncWater() {
    const request = ++motionRequest;
    if (reduce.matches || paused || !visible || document.hidden || !ready) {
      video.pause();
      if (reduce.matches) scene.classList.remove('water-ready');
      return;
    }
    try {
      await video.play();
      if (request === motionRequest) scene.classList.add('water-ready');
    } catch {
      if (request === motionRequest) scene.classList.remove('water-ready');
    }
  }
  function toggleWater() {
    if (reduce.matches) return;
    paused = !paused;
    if (paused) showControls();
    else hideControls();
    pauseButton.classList.toggle('is-paused', paused);
    scene.classList.toggle('is-paused', paused);
    pauseButton.setAttribute('aria-label', paused ? strings.playVideo : strings.pauseVideo);
    void syncWater();
  }

  Promise.all([...scene.querySelectorAll('.far, .near')].map(layer => layer.decode()))
    .then(() => {
      ready = true;
      scene.classList.add('is-ready');
      scene.tabIndex = 0;
      scene.setAttribute('role', 'group');
      scene.setAttribute('aria-label', strings.scene);
      scene.setAttribute('aria-describedby', 'scene-help');
      showScene(0);
    })
    .catch(() => {}); // A usable poster remains visible if either plate fails.

  if ('IntersectionObserver' in window) {
    new IntersectionObserver(([entry]) => {
      visible = entry.isIntersecting;
      void syncWater();
    }, { threshold: 0.24 }).observe(scene);
  } else visible = true;
  document.addEventListener('visibilitychange', () => void syncWater());
  reduce.addEventListener('change', () => {
    touch = null;
    cancelAnimationFrame(driftFrame);
    view = elevation = 0;
    shift(0, 0);
    void syncWater();
  });
  video.addEventListener('error', () => scene.classList.remove('water-ready'));
  video.addEventListener('playing', () => {
    if (!reduce.matches && !paused) scene.classList.add('water-ready');
  });

  // One field of view for every input: an identical point on the page gives
  // the same 2D viewpoint whether it was reached by a finger or a mouse.
  const vv = window.visualViewport;
  const normalScale = () => !vv || vv.scale <= 1.01;
  function syncViewport() {
    const rest = normalScale();
    document.documentElement.classList.toggle('is-zoomed', !rest);
    // Old Safari has no dvh; do not resize the composition during pinch-zoom.
    if (rest && !CSS.supports('height', '100dvh')) {
      page.style.setProperty('--legacy-viewport', (vv?.height || innerHeight) + 'px');
    }
  }
  syncViewport();
  vv?.addEventListener('resize', syncViewport, { passive: true });
  window.addEventListener('resize', syncViewport, { passive: true });

  function pointAt(x, y) {
    cancelAnimationFrame(driftFrame);
    const box = page.getBoundingClientRect();
    view = unit((x - box.left) / box.width * 2 - 1);
    elevation = unit((y - box.top) / box.height * 2 - 1);
    shift(view, elevation, true);
  }
  page.addEventListener('pointermove', event => {
    if (!ready || reduce.matches || !normalScale() || event.pointerType === 'touch') return;
    pointAt(event.clientX, event.clientY);
  }, { passive: true });
  page.addEventListener('pointerleave', event => {
    if (event.pointerType !== 'touch') driftTo();
  }, { passive: true });
  window.addEventListener('blur', driftTo);

  // Observe the entire hero, not just its screen. Never capture the original
  // button target, cancel a tap, or consume a multi-touch browser gesture.
  page.addEventListener('touchstart', event => {
    if (event.touches.length !== 1 || !normalScale()) {
      if (touch) { touch = null; driftTo(); }
      return;
    }
    const f = event.touches[0];
    touch = { id: f.identifier, x: f.clientX, y: f.clientY, dragged: false };
    if (ready && !reduce.matches) pointAt(f.clientX, f.clientY);
  }, { passive: true });
  page.addEventListener('touchmove', event => {
    if (!touch || event.touches.length !== 1 || !normalScale()) return;
    const f = event.touches[0];
    if (f.identifier !== touch.id) return;
    if (Math.hypot(f.clientX - touch.x, f.clientY - touch.y) > 6) touch.dragged = true;
    // Also covers iOS releases that don't apply overscroll-behavior to the
    // root. Wait for movement so a stationary tap still activates its target.
    if (touch.dragged && event.cancelable) event.preventDefault();
    if (ready && !reduce.matches) pointAt(f.clientX, f.clientY);
  }, { passive: false });
  function endTouch() {
    if (!touch) return;
    if (touch.dragged) lastDrag = performance.now();
    touch = null;
    if (!reduce.matches) driftTo();
  }
  page.addEventListener('touchend', endTouch, { passive: true });
  page.addEventListener('touchcancel', endTouch, { passive: true });
  scene.addEventListener('focusin', () => showControls(false));
  scene.addEventListener('focusout', event => {
    if (!scene.contains(event.relatedTarget)) hideControls();
  });
  scene.addEventListener('click', () => {
    if (performance.now() - lastDrag <= 450) return;
    toggleWater();
  });
  pauseButton.addEventListener('click', (event) => {
    event.stopPropagation();
    if (event.detail && performance.now() - lastDrag <= 450) return;
    toggleWater();
  });
  muteButton.addEventListener('click', (event) => {
    event.stopPropagation();
    if (event.detail && performance.now() - lastDrag <= 450) return;
    muted = !muted;
    video.muted = muted;
    muteButton.classList.toggle('is-muted', muted);
    muteButton.setAttribute('aria-label', muted ? strings.unmute : strings.mute);
  });
  scene.addEventListener('keydown', event => {
    if (event.target !== scene) return;
    if (event.key === ' ') { event.preventDefault(); toggleWater(); return; }
    const next = event.key === 'ArrowLeft' ? unit(view - 1)
      : event.key === 'ArrowRight' ? unit(view + 1)
      : event.key === 'Home' || event.key === 'Escape' ? 0 : null;
    if (next === null) return;
    event.preventDefault();
    cancelAnimationFrame(driftFrame);
    view = next; elevation = 0;
    shift(view);
  });
})();
