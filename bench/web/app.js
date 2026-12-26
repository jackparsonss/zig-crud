'use strict';

// Live benchmark dashboard. Events arrive over Server-Sent Events from the
// bench hub; every metric is stored per second, indexed from the start of the
// current run, and drawn with uPlot.

const $ = (id) => document.getElementById(id);

const INK = {
  text: '#eef0f4',
  text2: '#9aa3b5',
  text3: '#6b7387',
  grid: 'rgba(255, 255, 255, 0.055)',
  surface: '#10131a',
  offered: 'rgba(238, 240, 244, 0.55)',
};
const FONT = 'Inter, system-ui, -apple-system, "Segoe UI", sans-serif';

const SCENARIOS = {
  whoami: 'GET /whoami',
  get: 'GET /notes/:id',
  list: 'GET /notes',
  create: 'POST /notes',
  login: 'POST /login',
};
const SCENARIO_HINTS = {
  whoami: 'JWT check, no database',
  get: 'one indexed read',
  list: '100 rows serialized to JSON',
  create: 'one insert',
  login: 'Argon2id password check',
};

// Formatting

function fmtRate(v) {
  if (v == null) return '—';
  if (v < 1000) return String(Math.round(v));
  if (v < 10000) return (v / 1000).toFixed(2).replace(/\.?0+$/, '') + 'k';
  if (v < 1e6) return (v / 1000).toFixed(v < 1e5 ? 1 : 0).replace(/\.0$/, '') + 'k';
  return (v / 1e6).toFixed(2) + 'M';
}

function fmtMs(v) {
  if (v == null) return '—';
  if (v < 0.1) return (v * 1000).toFixed(0) + ' µs';
  if (v < 10) return v.toFixed(v < 1 ? 2 : 1) + ' ms';
  if (v < 1000) return Math.round(v) + ' ms';
  return (v / 1000).toFixed(v < 10000 ? 2 : 1) + ' s';
}

function fmtPct(v) {
  return v == null ? '—' : Math.round(v) + '%';
}

function fmtMB(v) {
  if (v == null) return '—';
  if (v < 10) return v.toFixed(1) + ' MB';
  if (v < 1024) return Math.round(v) + ' MB';
  return (v / 1024).toFixed(2) + ' GB';
}

function fmtDuration(s) {
  s = Math.max(0, Math.round(s));
  const m = Math.floor(s / 60);
  return m + ':' + String(s % 60).padStart(2, '0');
}

function withAlpha(hex, a) {
  const n = parseInt(hex.slice(1), 16);
  return `rgba(${n >> 16}, ${(n >> 8) & 255}, ${n & 255}, ${a})`;
}

function el(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text != null) node.textContent = text;
  return node;
}

// State

const METRICS = ['ok', 'errors', 'p50', 'p99', 'cpu', 'pgcpu', 'rss'];

const state = {
  hello: null,
  targets: [],
  t0: null,
  x: [],
  offered: [],
  series: {},
  latest: {}, // target -> { load, server }
  status: {}, // target -> { load, server }
  totals: {}, // target -> run totals for the results table
  run: null, // { spec, startMs, running, reason }
  control: null,
};

function resetData(t0) {
  state.t0 = t0;
  state.x = [];
  state.offered = [];
  for (const m of METRICS) {
    state.series[m] = {};
    for (const t of state.targets) state.series[m][t.name] = [];
  }
  state.totals = {};
  for (const t of state.targets) {
    state.totals[t.name] = { peak: 0, peakP50: null, peakP99: null, ok: 0, errors: 0, cpu: 0, pg: 0, rss: 0 };
  }
}

// Returns the row for second t, adding rows up to it.
function rowFor(t) {
  if (state.t0 == null) resetData(t);
  const i = t - state.t0;
  if (i < 0 || i > 6 * 3600) return -1;
  while (state.x.length <= i) {
    state.x.push(state.x.length);
    state.offered.push(null);
    for (const m of METRICS) for (const t of state.targets) state.series[m][t.name].push(null);
  }
  return i;
}

function plannedSeconds() {
  const spec = state.run?.spec;
  return spec ? spec.ramp_s + spec.hold_s : 0;
}

// Events

let dirty = true;

function onEvent(ev) {
  switch (ev.type) {
    case 'hello': onHello(ev); break;
    case 'run': onRun(ev); break;
    case 'control': {
      const i = rowFor(ev.t);
      if (i >= 0) state.offered[i] = ev.rate;
      state.control = ev;
      break;
    }
    case 'load': onLoad(ev); break;
    case 'server': onServer(ev); break;
    case 'status':
      (state.status[ev.target] ||= {})[ev.role] = ev;
      break;
    case 'log': addLog(ev); break;
  }
  dirty = true;
}

function onHello(ev) {
  const sameTargets = state.hello &&
    JSON.stringify(state.hello.targets) === JSON.stringify(ev.targets);
  state.hello = ev;
  state.targets = ev.targets;
  state.status = {};
  state.latest = {};
  state.run = null;
  state.control = null;
  state.t0 = null;
  resetData(null);
  state.t0 = null;
  $('title').textContent = ev.title;
  document.title = ev.title;
  $('logs').replaceChildren();
  if (!sameTargets) {
    buildCards();
    buildLegend();
    buildCharts();
  }
  fillForm(ev.run, ev.scenarios);
  $('replay-note').hidden = !ev.replay;
  for (const node of document.querySelectorAll('#drawer button, #drawer input, #drawer select')) {
    if (node.id !== 'drawer-close') node.disabled = !!ev.replay;
  }
}

function onRun(ev) {
  if (ev.state === 'running') {
    state.run = { spec: ev.spec, startMs: ev.start_ms, running: true };
    state.control = null;
    resetData(Math.floor(ev.start_ms / 1000));
  } else if (state.run) {
    state.run.running = false;
    state.run.reason = ev.reason;
  }
}

function onLoad(ev) {
  (state.latest[ev.target] ||= {}).load = ev;
  if (!ev.running) return;
  const i = rowFor(ev.t);
  if (i < 0) return;
  const s = state.series;
  const name = ev.target;
  s.ok[name][i] = ev.ok;
  s.errors[name][i] = ev.errors;
  s.p50[name][i] = ev.ok > 0 ? ev.p50 : null;
  s.p99[name][i] = ev.ok > 0 ? ev.p99 : null;
  if (state.offered[i] == null) state.offered[i] = ev.rate;

  const totals = state.totals[name];
  if (totals) {
    totals.ok += ev.ok;
    totals.errors += ev.errors;
    if (ev.ok > totals.peak) {
      totals.peak = ev.ok;
      totals.peakP50 = ev.p50;
      totals.peakP99 = ev.p99;
    }
  }
}

// Postgres's CPU as a share of the CPUs it may use: its own when the config
// pins it (db_cpus), otherwise the whole machine, which it shares with the
// server. Older recordings have no db_cores and shared the machine.
function pgShare(ev) {
  return ev.pg_cpu / Math.max(ev.db_cores || ev.cores, 1);
}

function onServer(ev) {
  (state.latest[ev.target] ||= {}).server = ev;
  const i = rowFor(ev.t);
  if (i < 0) return;
  const cpu = ev.alive ? ev.cpu / Math.max(ev.cores, 1) : null;
  const pg = pgShare(ev);
  state.series.cpu[ev.target][i] = cpu;
  state.series.pgcpu[ev.target][i] = pg;
  state.series.rss[ev.target][i] = ev.alive ? ev.rss_mb : null;
  const totals = state.totals[ev.target];
  if (totals && state.run?.running) {
    totals.cpu = Math.max(totals.cpu, cpu ?? 0);
    totals.pg = Math.max(totals.pg, pg);
    totals.rss = Math.max(totals.rss, ev.rss_mb ?? 0);
  }
}

// Cards and legend

const cardNodes = {};

function buildCards() {
  const root = $('cards');
  root.replaceChildren();
  root.style.setProperty('--count', state.targets.length);
  for (const t of state.targets) {
    const card = el('article', 'card');
    card.style.setProperty('--c', t.color);

    const head = el('div', 'card-head');
    head.append(el('span', 'swatch'), el('h2', null, t.name));
    const pill = el('span', 'pill');
    const pillDot = el('span', 'icon-dot');
    const pillText = el('span', null, 'Starting');
    pill.append(pillDot, pillText);
    head.append(pill);

    const hero = el('div', 'hero');
    const value = el('span', 'hero-value', '—');
    const peak = el('span', 'hero-peak');
    hero.append(value, el('span', 'hero-unit', 'req/s'), peak);

    const kv = el('dl', 'kv');
    const cells = {};
    for (const [key, label] of [['p50', 'p50'], ['p99', 'p99'], ['errors', 'Errors/s'], ['cpu', 'CPU'], ['rss', 'Memory']]) {
      const cell = el('div');
      const dd = el('dd', null, '—');
      cell.append(el('dt', null, label), dd);
      kv.append(cell);
      cells[key] = dd;
    }
    const health = el('div', 'health');

    card.append(head, hero, kv, health);
    root.append(card);
    cardNodes[t.name] = { pill, pillText, value, peak, cells, health };
  }
}

function buildLegend() {
  const root = $('legend');
  root.replaceChildren();
  for (const t of state.targets) {
    const item = el('span', 'legend-item');
    const key = el('span', 'legend-key');
    key.style.setProperty('--c', t.color);
    item.append(key, document.createTextNode(t.name));
    root.append(item);
  }
  const offered = el('span', 'legend-item');
  offered.append(el('span', 'legend-key dashed'), document.createTextNode('Offered load'));
  offered.style.textTransform = 'none';
  root.append(offered);
  root.append(el('span', 'legend-note', 'Hover a chart to read every server at that moment'));
}

function statusOf(name) {
  const st = state.status[name] || {};
  const server = st.server?.state;
  const load = st.load?.state;
  if (server === 'exited') return ['critical', 'Server exited', st.server.msg];
  if (server === 'error' || load === 'error') return ['critical', 'Error', (st.server?.msg || st.load?.msg)];
  if (server === 'disconnected' || load === 'disconnected') return ['critical', 'Disconnected', st.server?.msg || st.load?.msg];
  if (load === 'running') return ['good', 'Running'];
  if (load === 'ready') return ['neutral', 'Ready'];
  if (load === 'waiting') return ['warning', 'Waiting for server', st.load.msg];
  if (server === 'setup') return ['warning', 'Setting up'];
  return ['warning', 'Starting'];
}

function renderCards() {
  const i = state.x.length - 1;
  for (const t of state.targets) {
    const nodes = cardNodes[t.name];
    if (!nodes) continue;
    const [tone, label, detail] = statusOf(t.name);
    nodes.pill.dataset.tone = tone;
    nodes.pillText.textContent = label;
    nodes.pill.title = detail || '';

    const latest = state.latest[t.name] || {};
    const load = latest.load;
    const server = latest.server;
    const running = load?.running;
    nodes.value.textContent = running ? fmtRate(load.ok) : '—';
    nodes.value.classList.toggle('empty', !running);
    nodes.cells.p50.textContent = running && load.ok > 0 ? fmtMs(load.p50) : '—';
    nodes.cells.p99.textContent = running && load.ok > 0 ? fmtMs(load.p99) : '—';
    nodes.cells.errors.textContent = running ? fmtRate(load.errors) : '—';
    nodes.cells.cpu.textContent = server?.alive ? fmtPct(server.cpu / Math.max(server.cores, 1)) : '—';
    nodes.cells.rss.textContent = server?.alive ? fmtMB(server.rss_mb) : '—';

    const totals = state.totals[t.name];
    nodes.peak.replaceChildren();
    if (totals && totals.peak > 0) {
      nodes.peak.append('peak ', el('strong', null, fmtRate(totals.peak)));
    }

    const health = [];
    if (server) {
      // Near 100%, the database is what's holding the server back.
      const pg = pgShare(server);
      health.push([pg >= 85 ? 'warn' : '', `Postgres ${fmtPct(pg)} CPU`]);
      if (server.alive) health.push(['', `${server.threads} threads`]);
      if (server.steal >= 5) health.push(['warn', `Server CPU steal ${fmtPct(server.steal)}`]);
    }
    if (load) {
      const loadBusy = load.sys_cpu;
      health.push([loadBusy >= 85 ? 'warn' : '', `Load generator ${fmtPct(loadBusy)} CPU`]);
      if (load.steal >= 5) health.push(['warn', `Load box steal ${fmtPct(load.steal)}`]);
      if (running && load.queued > 0) health.push(['', `${fmtRate(load.queued)} queued`]);
    }
    nodes.health.replaceChildren(...health.map(([cls, text]) => el('span', cls, text)));
  }
}

// Header

function renderHeader() {
  const run = state.run;
  const control = state.control;
  const subtitle = $('subtitle');
  if (!run) {
    subtitle.textContent = state.hello?.replay
      ? 'Replay · waiting for a run'
      : 'Idle · press C for controls';
    $('offered').textContent = '—';
    $('offered').classList.add('empty');
    $('phase').textContent = 'Idle';
    $('elapsed').textContent = '0:00';
    $('total').textContent = '';
    $('progress').style.width = '0';
    return;
  }

  const spec = run.spec;
  const ramp = spec.steps >= 2
    ? `${fmtRate(spec.start_rate)} → ${fmtRate(spec.end_rate)} req/s in ${spec.steps} steps`
    : `${fmtRate(spec.start_rate)} → ${fmtRate(spec.end_rate)} req/s`;
  subtitle.textContent = `${SCENARIOS[spec.scenario] || spec.scenario} · ${SCENARIO_HINTS[spec.scenario] || ''} · ${ramp} · ${spec.conns} connections`;

  const total = plannedSeconds();
  const elapsed = control ? control.elapsed : 0;
  $('offered').textContent = run.running && control ? fmtRate(control.rate) : '—';
  $('offered').classList.toggle('empty', !(run.running && control));
  $('elapsed').textContent = fmtDuration(elapsed);
  $('total').textContent = spec.hold_s > 0 ? `/ ${fmtDuration(total)}` : '';

  let phase = 'Ramping';
  if (!run.running) phase = run.reason === 'finished' ? 'Finished' : 'Stopped';
  else if (control?.phase === 'held') phase = 'Held';
  else if (control?.phase === 'manual') phase = 'Manual rate';
  else if (control?.phase === 'hold') phase = spec.hold_s > 0 ? 'Holding' : 'Holding until stopped';
  $('phase').textContent = phase;
  $('hold-btn').textContent = control?.phase === 'held' ? 'Resume' : 'Hold';

  const progress = total > 0 ? Math.min(elapsed / total, 1) : 0;
  $('progress').style.width = (run.running ? progress * 100 : (run.reason === 'finished' ? 100 : progress * 100)) + '%';
}

// Charts

const CHARTS = [
  { key: 'throughput', metric: 'ok', fmt: fmtRate, offered: true },
  { key: 'p99', metric: 'p99', fmt: fmtMs, log: true },
  { key: 'p50', metric: 'p50', fmt: fmtMs, log: true },
  { key: 'errors', metric: 'errors', fmt: fmtRate },
  { key: 'cpu', metric: 'cpu', fmt: fmtPct, max: 100, companion: { metric: 'pgcpu', name: 'Postgres' } },
  { key: 'memory', metric: 'rss', fmt: fmtMB },
];

const charts = [];
let hovered = null;

function gradientFill(color) {
  return (u) => {
    const { top, height } = u.bbox;
    const g = u.ctx.createLinearGradient(0, top, 0, top + height);
    g.addColorStop(0, withAlpha(color, 0.16));
    g.addColorStop(1, withAlpha(color, 0));
    return g;
  };
}

function buildCharts() {
  for (const c of charts) c.u.destroy();
  charts.length = 0;
  const spline = uPlot.paths.spline();
  const linear = uPlot.paths.linear();
  const stepped = uPlot.paths.stepped({ align: 1 });

  for (const def of CHARTS) {
    const plot = document.querySelector(`[data-chart="${def.key}"] .plot`);
    plot.replaceChildren();
    const series = [{}];
    for (const t of state.targets) {
      series.push({
        label: t.name,
        stroke: t.color,
        width: 2,
        spanGaps: true,
        paths: def.log ? linear : spline,
        // Only throughput gets an area fill: overlapping fills elsewhere
        // just muddy into gray.
        fill: def.offered ? gradientFill(t.color) : undefined,
        points: { show: false },
      });
    }
    // A dotted line per server for a second measure in the same colors, such
    // as each server's Postgres on the CPU chart.
    if (def.companion) {
      for (const t of state.targets) {
        series.push({
          label: `${t.name} ${def.companion.name}`,
          stroke: withAlpha(t.color, 0.85),
          width: 1.5,
          dash: [2, 4],
          spanGaps: true,
          paths: spline,
          points: { show: false },
        });
      }
    }
    if (def.offered) {
      series.push({
        label: 'Offered',
        stroke: INK.offered,
        width: 1.5,
        dash: [6, 5],
        spanGaps: true,
        paths: stepped,
        points: { show: false },
      });
    }

    const axis = {
      stroke: INK.text3,
      font: `12px ${FONT}`,
      grid: { stroke: INK.grid, width: 1 },
      ticks: { show: false },
    };
    const opts = {
      width: Math.max(plot.clientWidth, 100),
      height: Math.max(plot.clientHeight, 100),
      padding: [12, 56, 0, 0],
      legend: { show: false },
      cursor: {
        sync: { key: 'bench' },
        drag: { x: false, y: false, setScale: false },
        points: { size: 9, width: 2, fill: INK.surface },
      },
      scales: {
        x: { time: false, range: (u, min, max) => [0, Math.max(plannedSeconds(), max || 0, 30)] },
        y: def.log
          ? { distr: 3, log: 10 }
          : { range: (u, min, max) => [0, def.max ?? Math.max((max || 0) * 1.12, def.metric === 'errors' ? 10 : 1)] },
      },
      axes: [
        { ...axis, size: 30, gap: 6, space: 80, values: (u, vals) => vals.map((v) => fmtDuration(v)) },
        {
          ...axis,
          size: 66,
          gap: 8,
          space: 34,
          splits: def.log ? logSplits : undefined,
          values: (u, vals) => vals.map((v) => (v == null ? '' : def.fmt(v))),
        },
      ],
      series,
      hooks: {
        draw: [(u) => drawEndLabels(u)],
        setCursor: [(u) => renderTooltip(u, def)],
      },
    };
    const u = new uPlot(opts, chartData(def), plot);
    u.over.addEventListener('mouseenter', () => { hovered = u; });
    u.over.addEventListener('mouseleave', () => { hovered = null; $('tooltip').hidden = true; });
    charts.push({ def, u, plot });
  }
  resizeCharts();
}

// Gridlines at 1, 2 and 5 of each power of ten, not at every minor tick.
function logSplits(u, axisIdx, min, max) {
  const splits = [];
  for (let p = Math.floor(Math.log10(min)); p <= Math.ceil(Math.log10(max)); p++) {
    for (const m of [1, 2, 5]) {
      const v = m * 10 ** p;
      if (v >= min * 0.999 && v <= max * 1.001) splits.push(+v.toPrecision(3));
    }
  }
  return splits;
}

function chartData(def) {
  const data = [state.x];
  for (const t of state.targets) data.push(state.series[def.metric]?.[t.name] ?? []);
  if (def.companion) {
    for (const t of state.targets) data.push(state.series[def.companion.metric]?.[t.name] ?? []);
  }
  if (def.offered) data.push(state.offered);
  return data;
}

// Labels each line where it currently ends, nudging labels apart so they
// never overlap.
function drawEndLabels(u) {
  const dpr = devicePixelRatio || 1;
  const ctx = u.ctx;
  const labels = [];
  state.targets.forEach((t, k) => {
    const data = u.data[k + 1];
    if (!data) return;
    let i = data.length - 1;
    while (i >= 0 && data[i] == null) i--;
    if (i < 0) return;
    const x = u.valToPos(u.data[0][i], 'x', true);
    const y = u.valToPos(data[i], 'y', true);
    if (!Number.isFinite(x) || !Number.isFinite(y)) return;
    labels.push({ x, y, ly: y, t });
  });
  if (!labels.length) return;

  // Push overlapping labels apart, then re-centre the group on where the
  // lines actually end so it doesn't drift off them, and keep it in the plot.
  const gap = 16 * dpr;
  labels.sort((a, b) => a.ly - b.ly);
  for (let k = 1; k < labels.length; k++) {
    labels[k].ly = Math.max(labels[k].ly, labels[k - 1].ly + gap);
  }
  const mean = (key) => labels.reduce((sum, l) => sum + l[key], 0) / labels.length;
  const shift = mean('y') - mean('ly');
  const top = u.bbox.top + 8 * dpr;
  const bottom = u.bbox.top + u.bbox.height - 8 * dpr;
  for (const l of labels) l.ly += shift;
  const over = labels[labels.length - 1].ly - bottom;
  if (over > 0) for (const l of labels) l.ly -= over;
  const under = top - labels[0].ly;
  if (under > 0) for (const l of labels) l.ly += under;

  ctx.save();
  ctx.font = `600 ${12 * dpr}px ${FONT}`;
  ctx.textAlign = 'left'; // uPlot leaves it centered after drawing axes
  ctx.textBaseline = 'middle';
  for (const l of labels) {
    // The endpoint: a dot with a ring of the surface color.
    ctx.beginPath();
    ctx.arc(l.x, l.y, 4.5 * dpr, 0, Math.PI * 2);
    ctx.fillStyle = INK.surface;
    ctx.fill();
    ctx.beginPath();
    ctx.arc(l.x, l.y, 3.2 * dpr, 0, Math.PI * 2);
    ctx.fillStyle = l.t.color;
    ctx.fill();

    const name = l.t.name.charAt(0).toUpperCase() + l.t.name.slice(1);
    const maxX = u.bbox.left + u.bbox.width + 52 * dpr - ctx.measureText(name).width;
    const tx = Math.min(l.x + 12 * dpr, maxX);
    // A halo of the surface color keeps the label legible over the lines.
    ctx.lineWidth = 4 * dpr;
    ctx.lineJoin = 'round';
    ctx.strokeStyle = INK.surface;
    ctx.strokeText(name, tx, l.ly);
    ctx.fillStyle = INK.text2;
    ctx.fillText(name, tx, l.ly);
  }
  ctx.restore();
}

function renderTooltip(u, def) {
  const tip = $('tooltip');
  if (u !== hovered) return;
  const i = u.cursor.idx;
  if (i == null || u.cursor.left < 0) {
    tip.hidden = true;
    return;
  }
  tip.replaceChildren();
  tip.append(el('div', 'tooltip-head', fmtDuration(state.x[i]) + ' into the run'));
  const rows = state.targets.map((t, k) => ({ t, v: u.data[k + 1][i] }));
  rows.sort((a, b) => (b.v ?? -Infinity) - (a.v ?? -Infinity));
  for (const { t, v } of rows) {
    const row = el('div', 'tooltip-row');
    const key = el('span', 'key');
    key.style.setProperty('--c', t.color);
    row.append(key, el('strong', null, def.fmt(v)), el('span', 'name', t.name));
    tip.append(row);
  }
  if (def.companion) {
    const n = state.targets.length;
    const extra = state.targets.map((t, k) => ({ t, v: u.data[n + k + 1][i] }));
    extra.sort((a, b) => (b.v ?? -Infinity) - (a.v ?? -Infinity));
    for (const { t, v } of extra) {
      const row = el('div', 'tooltip-row');
      const key = el('span', 'key dotted');
      key.style.setProperty('--c', t.color);
      row.append(key, el('strong', null, def.fmt(v)), el('span', 'name', `${t.name} ${def.companion.name}`));
      tip.append(row);
    }
  }
  if (def.offered && state.offered[i] != null) {
    const row = el('div', 'tooltip-row');
    row.append(el('span', 'key dashed'), el('strong', null, fmtRate(state.offered[i])), el('span', 'name', 'offered'));
    tip.append(row);
  }

  tip.hidden = false;
  const rect = u.over.getBoundingClientRect();
  const x = rect.left + u.cursor.left;
  const y = rect.top + u.cursor.top;
  const w = tip.offsetWidth;
  const h = tip.offsetHeight;
  const left = x + 16 + w > innerWidth ? x - 16 - w : x + 16;
  tip.style.left = Math.max(8, left) + 'px';
  tip.style.top = Math.min(Math.max(8, y - h / 2), innerHeight - h - 8) + 'px';
}

function resizeCharts() {
  for (const c of charts) {
    const w = Math.floor(c.plot.clientWidth);
    const h = Math.floor(c.plot.clientHeight);
    if (w > 0 && h > 0 && (w !== c.u.width || h !== c.u.height)) c.u.setSize({ width: w, height: h });
  }
}

new ResizeObserver(() => resizeCharts()).observe(document.querySelector('.charts'));

function renderCharts() {
  for (const c of charts) c.u.setData(chartData(c.def));
}

// Results table: the accessible, readable-without-hovering view of a run.

function renderResults() {
  const body = $('results-body');
  const spec = state.run?.spec;
  $('results-scenario').textContent = spec ? `· ${SCENARIOS[spec.scenario]} · ${SCENARIO_HINTS[spec.scenario]}` : '';
  const rows = state.targets.map((t) => ({ t, s: state.totals[t.name] }));
  const best = {
    peak: Math.max(...rows.map((r) => r.s?.peak || 0)),
    p99: Math.min(...rows.filter((r) => r.s?.peakP99 != null).map((r) => r.s.peakP99)),
    rss: Math.min(...rows.filter((r) => r.s?.rss > 0).map((r) => r.s.rss)),
  };
  body.replaceChildren(...rows.map(({ t, s }) => {
    const tr = el('tr');
    const name = el('td');
    const sw = el('span', 'swatch');
    sw.style.setProperty('--c', t.color);
    name.append(sw, document.createTextNode(t.name));
    const total = s ? s.ok + s.errors : 0;
    const cells = [
      [s?.peak ? fmtRate(s.peak) + ' req/s' : '—', s?.peak > 0 && s.peak === best.peak],
      [fmtMs(s?.peakP50), false],
      [fmtMs(s?.peakP99), s?.peakP99 != null && s.peakP99 === best.p99],
      [total ? ((s.errors / total) * 100).toFixed(s.errors ? 2 : 0) + '%' : '—', false],
      [s?.cpu ? fmtPct(s.cpu) : '—', false],
      [s?.pg ? fmtPct(s.pg) : '—', false],
      [s?.rss ? fmtMB(s.rss) : '—', s?.rss > 0 && s.rss === best.rss],
    ];
    tr.append(name, ...cells.map(([text, isBest]) => el('td', isBest ? 'best' : null, text)));
    return tr;
  }));
}

// Controls

function fillForm(run, scenarios) {
  const select = $('scenario');
  select.replaceChildren(...(scenarios || Object.keys(SCENARIOS)).map((s) => {
    const opt = el('option', null, `${SCENARIOS[s] || s} · ${SCENARIO_HINTS[s] || ''}`);
    opt.value = s;
    return opt;
  }));
  const form = $('run-form');
  for (const [key, value] of Object.entries(run || {})) {
    if (form.elements[key]) form.elements[key].value = value;
  }
  $('rate-slider').max = Math.max(1000, Math.ceil(((run?.end_rate || 20000) * 1.5) / 1000) * 1000);
  describePlan();
}

function readForm() {
  const form = $('run-form');
  const num = (name) => Number(form.elements[name].value || 0);
  return {
    scenario: form.elements.scenario.value,
    start_rate: num('start_rate'),
    end_rate: num('end_rate'),
    ramp_s: num('ramp_s'),
    steps: Math.round(num('steps')),
    hold_s: num('hold_s'),
    conns: Math.round(num('conns')),
    timeout_ms: Math.round(num('timeout_ms')),
  };
}

function describePlan() {
  const s = readForm();
  const shape = s.steps >= 2
    ? `in ${s.steps} steps of ${fmtDuration(s.ramp_s / s.steps)}`
    : 'smoothly';
  const end = s.hold_s > 0 ? `holds for ${fmtDuration(s.hold_s)}, then stops` : 'holds until you stop it';
  $('plan').textContent = `Ramps from ${fmtRate(s.start_rate)} to ${fmtRate(s.end_rate)} req/s ${shape} over ${fmtDuration(s.ramp_s)}, then ${end}. Every server gets the same rate at the same moment.`;
}

async function post(path, body) {
  const res = await fetch(path, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: body ? JSON.stringify(body) : undefined,
  });
  if (!res.ok) throw new Error((await res.text()).trim() || res.statusText);
  return res;
}

async function act(fn) {
  $('form-error').textContent = '';
  try {
    await fn();
  } catch (err) {
    $('form-error').textContent = err.message;
  }
}

$('run-form').addEventListener('input', describePlan);
$('run-form').addEventListener('submit', (e) => {
  e.preventDefault();
  act(() => post('/api/start', readForm()));
});
$('hold-btn').addEventListener('click', () => act(() => post('/api/hold')));
$('stop-btn').addEventListener('click', () => act(() => post('/api/stop')));
$('rate-slider').addEventListener('input', (e) => { $('rate-input').value = e.target.value; });
$('rate-btn').addEventListener('click', () => act(() => post('/api/rate', { rate: Number($('rate-input').value || 0) })));
$('rate-input').addEventListener('keydown', (e) => {
  if (e.key === 'Enter') act(() => post('/api/rate', { rate: Number(e.target.value || 0) }));
});

function toggleDrawer(show = $('drawer').hidden) {
  $('drawer').hidden = !show;
}
function toggleResults(show = $('results').hidden) {
  $('results').hidden = !show;
  if (show) renderResults();
}
$('controls-btn').addEventListener('click', () => toggleDrawer());
$('drawer-close').addEventListener('click', () => toggleDrawer(false));
$('results-btn').addEventListener('click', () => toggleResults());
$('results-close').addEventListener('click', () => toggleResults(false));
$('results').addEventListener('click', (e) => { if (e.target === $('results')) toggleResults(false); });

document.addEventListener('keydown', (e) => {
  if (e.target.closest('input, select, textarea') || e.metaKey || e.ctrlKey || e.altKey) return;
  if (e.key === 'c') toggleDrawer();
  else if (e.key === 'r') toggleResults();
  else if (e.key === 'Escape') { toggleDrawer(false); toggleResults(false); }
});

// Agents and logs

function renderAgents() {
  const list = $('agents');
  list.replaceChildren(...state.targets.map((t) => {
    const li = el('li');
    li.style.setProperty('--c', t.color);
    const st = state.status[t.name] || {};
    const describe = (role) => {
      const s = st[role];
      return s ? s.state + (s.msg ? ` (${s.msg})` : '') : 'no word yet';
    };
    li.append(
      el('span', 'agent-name', t.name),
      el('span', 'agent-detail', `server: ${describe('server')}`),
      el('span'),
      el('span', 'agent-detail', `load: ${describe('load')}`),
    );
    return li;
  }));
}

function addLog(ev) {
  const list = $('logs');
  const color = state.targets.find((t) => t.name === ev.target)?.color || INK.text3;
  const li = el('li');
  li.style.setProperty('--c', color);
  li.append(el('span', 'log-target', ev.target || ''), el('span', null, ev.msg));
  const atBottom = list.scrollTop + list.clientHeight >= list.scrollHeight - 4;
  list.append(li);
  while (list.children.length > 300) list.firstChild.remove();
  if (atBottom) list.scrollTop = list.scrollHeight;
}

// Render loop: events mark the page dirty, and it redraws at most four times
// a second.

setInterval(() => {
  if (!dirty || !state.hello) return;
  dirty = false;
  renderHeader();
  renderCards();
  renderCharts();
  if (!$('drawer').hidden) {
    renderAgents();
    const rateInput = $('rate-input');
    if (document.activeElement !== rateInput && state.control && state.run?.running) {
      rateInput.value = Math.round(state.control.rate);
      $('rate-slider').value = Math.round(state.control.rate);
    }
  }
  if (!$('results').hidden) renderResults();
}, 250);

// #controls or #results in the URL opens that panel, handy for a bookmark.
if (location.hash === '#controls') toggleDrawer(true);
if (location.hash === '#results') toggleResults(true);

function connect() {
  const source = new EventSource('/events');
  source.onmessage = (e) => onEvent(JSON.parse(e.data));
  source.onerror = () => {
    $('subtitle').textContent = 'Reconnecting to the bench hub…';
  };
}
connect();
