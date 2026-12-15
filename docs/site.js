const menu = document.querySelector('.menu');
const mast = document.querySelector('.mast');
const isOpen = () => menu.getAttribute('aria-expanded') === 'true';
const closeMenu = () => menu.setAttribute('aria-expanded', 'false');

menu.hidden = false;
menu.addEventListener('click', () => menu.setAttribute('aria-expanded', String(!isOpen())));
document.addEventListener('click', event => {
  if (!menu.contains(event.target)) closeMenu();
});
document.addEventListener('focusin', event => {
  if (!mast.contains(event.target)) closeMenu();
});
document.addEventListener('keydown', event => {
  if (event.key === 'Escape' && isOpen()) {
    closeMenu();
    menu.focus();
  }
});
matchMedia('(max-width: 650px)').addEventListener('change', closeMenu);

if (document.querySelector('.hero')) {
  examples();
  trace(document.querySelector('.wave'));
}

function examples() {
  const film = document.querySelector('#theater');
  const player = film.querySelector('video');
  const opener = document.querySelector('.watch');
  const rule = document.querySelector('#rule');
  const person = document.querySelector('#person');
  const notice = document.querySelector('#notice');
  const sample = new Audio();
  let current = null;

  function stopSample() {
    sample.pause();
    if (current) current.setAttribute('aria-pressed', 'false');
    current = null;
  }
  sample.addEventListener('ended', stopSample);
  document.querySelectorAll('[data-audio]').forEach(button => {
    button.addEventListener('click', async () => {
      const stopping = current === button;
      stopSample();
      if (stopping) return;
      current = button;
      notice.textContent = '';
      button.setAttribute('aria-pressed', 'true');
      sample.src = 'assets/' + button.dataset.audio + '.mp3';
      try {
        await sample.play();
      } catch (error) {
        if (current !== button || error.name === 'AbortError') return;
        stopSample();
        notice.textContent = 'Audio unavailable. You can still read the example.';
      }
    });
  });

  function spelling() {
    person.textContent = rule.checked ? 'Tai' : 'Ty';
  }
  rule.addEventListener('change', spelling);
  window.addEventListener('pageshow', spelling);
  window.addEventListener('pagehide', stopSample);

  if (film.showModal) {
    opener.addEventListener('click', event => {
      if (event.ctrlKey || event.metaKey || event.altKey || event.shiftKey) return;
      event.preventDefault();
      stopSample();
      const portrait = matchMedia('(orientation: portrait)').matches;
      film.classList.toggle('portrait-film', portrait);
      film.querySelector('p').hidden = true;
      if (!player.src || player.dataset.portrait !== String(portrait)) {
        player.dataset.portrait = portrait;
        player.src = portrait ? 'assets/film-portrait.mp4' : opener.href;
      }
      film.showModal();
      player.currentTime = 0;
      player.play().catch(error => {
        if (error.name !== 'AbortError' && film.open) film.querySelector('p').hidden = false;
      });
    });
    film.addEventListener('click', event => {
      if (event.target === film) film.close();
    });
    film.addEventListener('close', () => {
      player.pause();
      opener.focus({preventScroll: true});
    });
  }
}

// Fan fine strands between three traveling curves, like the keyboard's VoiceTrace.
function trace(canvas) {
  const ctx = canvas.getContext('2d');
  if (!ctx) return;
  const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)');
  const start = performance.now();
  let frame, width, height;

  function draw(t) {
    ctx.globalCompositeOperation = 'source-over';
    ctx.clearRect(0, 0, width, height);
    const narrow = width <= 650;
    const steps = Math.ceil(width / 2);
    const pts = [];
    for (let k = 0; k <= steps; k++) {
      const x = k / steps;
      const phase = x * Math.PI * (narrow ? 7 : 10.6);
      const a = phase + .53 * Math.sin(phase * .59 + t);
      const falloff = narrow ? Math.sin(Math.PI * x) : Math.sin(Math.PI * 2 * x);
      const spread = .12 + .88 * Math.abs(falloff);
      const r = height * (narrow ? .25 : .285) * spread;
      const y = height * .5 + .2 * r * Math.sin(phase * 1.06 - t);
      const front = .85 * r * Math.sin(a * .91 + t * 1.7);
      const middle = r * Math.sin(a - t * 1.27 - .7);
      const back = r * .67 * Math.cos(phase * 1.21 + 1.65 + t);
      pts.push([x * width, y, front, middle, back, r, a]);
    }
    const light = ctx.createLinearGradient(0, 0, width, 0);
    light.addColorStop(0, '#d5d6e198');
    light.addColorStop(.2, '#fbfbff');
    light.addColorStop(.50, '#bcbdc8');
    light.addColorStop(.78, '#fff');
    light.addColorStop(1, '#d5d6e198');
    ctx.strokeStyle = light;
    ctx.globalCompositeOperation = 'lighter';
    const count = narrow ? 15 : 26;
    for (let line = -count; line <= count; line++) {
      const f = line / count;
      const u = Math.abs(f);
      const bow = .28 * Math.sin(f * Math.PI);
      ctx.beginPath();
      for (const point of pts) {
        const [x, y, a, b, c, r, phase] = point;
        const ridge = r * bow * Math.sin(.85 * phase - 1.35 * t + 2 * f);
        ctx.lineTo(x, y + b * (1 - u) + (f < 0 ? a : c) * u + ridge);
      }
      ctx.lineWidth = .65 + .21 * Math.cos(f * 6);
      ctx.globalAlpha = .11 + .26 * Math.cos(f * 3.4) ** 2 + .14 * (1 - u);
      ctx.stroke();
      if (line === 0) {
        for (const [pen, alpha] of [[36,.016],[21,.024],[14,.036],[9,.057],[6,.09],[3.6,.19],[1.65,.92]]) {
          ctx.lineWidth = narrow ? pen * .74 : pen;
          ctx.globalAlpha = alpha;
          ctx.stroke();
        }
      }
    }
  }
  function animate(now) {
    const elapsed = reduceMotion.matches ? 1 : Math.min(1, (now - start) / 4650);
    draw(.47 - 2.14 * Math.pow(1 - elapsed, 2));
    if (elapsed < 1) frame = requestAnimationFrame(animate);
  }
  function layout() {
    cancelAnimationFrame(frame);
    const rect = canvas.getBoundingClientRect();
    width = rect.width;
    height = rect.height;
    const ratio = Math.min(window.devicePixelRatio || 1, 2);
    canvas.width = Math.round(width * ratio);
    canvas.height = Math.round(height * ratio);
    ctx.scale(ratio, ratio);
    animate(performance.now());
  }
  new ResizeObserver(layout).observe(canvas);
  reduceMotion.addEventListener('change', layout);
}
