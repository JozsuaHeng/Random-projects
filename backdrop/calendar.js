/*
  Backdrop — draws Google Calendar months as a desktop wallpaper.

  Two ways this page runs:
    1. Inside the Backdrop Mac app: the app downloads your calendar's .ics
       file and hands it to this page via window.Backdrop.setData(...).
    2. In a normal browser (e.g. GitHub Pages): no app, so it shows a demo
       with made-up sample events.
*/
(() => {
  'use strict';

  const bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.backdrop;
  const inApp = !!bridge;
  const post = (msg) => { if (bridge) bridge.postMessage(msg); };

  const DAY = 86400000;
  const THEMES = ['auto', 'midnight', 'sunset', 'ocean', 'forest', 'graphite', 'paper', 'blush'];

  // The current theme's six calendar colours (--pal-1 … --pal-6 in calendar.css).
  function themePalette() {
    const cs = getComputedStyle(document.documentElement);
    return [1, 2, 3, 4, 5, 6].map((i) => cs.getPropertyValue(`--pal-${i}`).trim() || '#6c8cff');
  }

  const state = {
    months: 3,
    offset: 0,          // how many months before/after the current month to start
    weekStart: 1,       // 0 = Sunday, 1 = Monday
    interactive: !inApp,
    calendars: [],      // parsed calendars: { name, color, singles: [...], recurring: [ICAL.Event] }
    fetchedAt: null,
    errors: [],
    demo: true,
    renderedDay: null,
    theme: 'auto',
    colorOverrides: {},  // calendar name → colour you picked yourself
  };

  // Give every calendar its colour: your own pick if you made one, else the theme's.
  function applyColors() {
    const pal = themePalette();
    state.calendars.forEach((c, i) => { c.color = state.colorOverrides[c.name] || pal[i % pal.length]; });
  }

  function setTheme(name) {
    state.theme = THEMES.includes(name) ? name : 'auto';
    document.documentElement.dataset.theme = state.theme;
    $('themeSel').value = state.theme;
    applyColors();
    render();
  }

  const $ = (id) => document.getElementById(id);
  const grid = $('grid');

  if (inApp) document.body.classList.add('in-app');

  /* ---------------------------------------------------------------- dates */

  const startOfDay = (d) => new Date(d.getFullYear(), d.getMonth(), d.getDate());
  const addDays = (d, n) => new Date(d.getFullYear(), d.getMonth(), d.getDate() + n);
  const dayKey = (d) => `${d.getFullYear()}-${d.getMonth() + 1}-${d.getDate()}`;

  const uses12h = (() => {
    try { return /h12|h11/.test(new Intl.DateTimeFormat([], { hour: 'numeric' }).resolvedOptions().hourCycle || ''); }
    catch (e) { return false; }
  })();

  function shortTime(d) {
    const h = d.getHours(), m = d.getMinutes();
    if (!uses12h) return `${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}`;
    const hh = h % 12 || 12;
    return `${hh}${m ? ':' + String(m).padStart(2, '0') : ''}${h < 12 ? 'a' : 'p'}`;
  }
  const longTime = (d) => d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  const longDate = (d) => d.toLocaleDateString([], { weekday: 'short', day: 'numeric', month: 'short' });

  /* ----------------------------------------------------------- .ics parsing */

  // Turn an ical.js time into a normal JavaScript Date.
  // All-day dates and "floating" times (no timezone) are read as local time.
  function jsDate(t) {
    if (t.isDate || !t.zone || t.zone.tzid === 'floating') {
      return new Date(t.year, t.month - 1, t.day, t.hour || 0, t.minute || 0, t.second || 0);
    }
    return t.toJSDate();
  }

  function makeEvent(item, startT, endT, cal) {
    if (!startT) return null;
    const allDay = !!startT.isDate;
    const start = jsDate(startT);
    let end = endT ? jsDate(endT) : null;
    if (!end || end < start) end = new Date(start.getTime() + (allDay ? DAY : 0));
    if (allDay && end.getTime() === start.getTime()) end = new Date(start.getTime() + DAY);
    return {
      title: item.summary || '(No title)',
      location: item.location || '',
      start, end, allDay,
      c: cal, // the calendar it belongs to (holds name + colour)
    };
  }

  const isCancelled = (comp) => String(comp.getFirstPropertyValue('status') || '').toUpperCase() === 'CANCELLED';

  // Read one .ics file. Repeating events are kept as "rules" and expanded
  // later, only for the months on screen (a weekly event has no end date!).
  function parseCalendar(raw, index) {
    const comp = new ICAL.Component(ICAL.parse(raw.ics));
    for (const tz of comp.getAllSubcomponents('vtimezone')) {
      try { ICAL.TimezoneService.register(tz); } catch (e) { /* already known */ }
    }
    const cal = {
      name: raw.name || comp.getFirstPropertyValue('x-wr-calname') || `Calendar ${index + 1}`,
      color: null, // set by applyColors()
      singles: [],
      recurring: [],
    };

    const masters = new Map();
    const exceptions = [];
    const singlesRaw = [];
    for (const ve of comp.getAllSubcomponents('vevent')) {
      // An "exception" is one edited/cancelled occurrence of a repeating event.
      if (ve.hasProperty('recurrence-id')) { exceptions.push(ve); continue; }
      const ev = new ICAL.Event(ve);
      if (ev.isRecurring()) masters.set(ev.uid, ev);
      else if (!isCancelled(ve)) singlesRaw.push(ev);
    }
    for (const ex of exceptions) {
      const master = masters.get(ex.getFirstPropertyValue('uid'));
      if (master) master.relateException(new ICAL.Event(ex));
      else if (!isCancelled(ex)) singlesRaw.push(new ICAL.Event(ex));
    }
    cal.singles = singlesRaw.map((ev) => makeEvent(ev, ev.startDate, ev.endDate, cal)).filter(Boolean);
    cal.recurring = [...masters.values()];
    return cal;
  }

  // All events (one-off + every occurrence of repeating ones) in [from, to).
  function eventsBetween(from, to) {
    const out = [];
    const stopAfter = to.getTime() + 40 * DAY;
    for (const cal of state.calendars) {
      for (const e of cal.singles) if (e.end > from && e.start < to) out.push(e);
      for (const ev of cal.recurring || []) {
        let it;
        try { it = ev.iterator(); } catch (e) { continue; }
        let next, guard = 0;
        while ((next = it.next()) && guard++ < 50000) {
          if (jsDate(next).getTime() > stopAfter) break;
          let d;
          try { d = ev.getOccurrenceDetails(next); } catch (e) { continue; }
          if (isCancelled(d.item.component)) continue;
          const e = makeEvent(d.item, d.startDate, d.endDate, cal);
          if (e && e.end > from && e.start < to) out.push(e);
        }
      }
    }
    return out;
  }

  // Group events by the days they touch.
  function byDay(events) {
    const map = new Map();
    for (const e of events) {
      let d = startOfDay(e.start);
      // End is exclusive: an event ending exactly at midnight doesn't spill over.
      const lastMoment = new Date(Math.max(e.start.getTime(), e.end.getTime() - 1));
      const last = startOfDay(lastMoment);
      let first = true;
      while (d <= last) {
        const k = dayKey(d);
        if (!map.has(k)) map.set(k, []);
        map.get(k).push({ ev: e, continued: !first });
        first = false;
        d = addDays(d, 1);
      }
    }
    for (const list of map.values()) {
      list.sort((a, b) =>
        (b.ev.allDay - a.ev.allDay) ||
        (a.ev.allDay ? 0 : a.ev.start - b.ev.start) ||
        a.ev.title.localeCompare(b.ev.title));
    }
    return map;
  }

  /* ------------------------------------------------------------- demo data */

  function demoCalendars() {
    const now = new Date();
    const y = now.getFullYear(), m = now.getMonth();
    const cals = [
      { name: 'Personal', color: null, singles: [], recurring: [] },
      { name: 'Travel', color: null, singles: [], recurring: [] },
      { name: 'Friends', color: null, singles: [], recurring: [] },
    ];
    const add = (c, mo, day, h, min, durMin, title, location = '') => {
      const s = new Date(y, m + mo, day, h, min);
      cals[c].singles.push({ title, location, start: s, end: new Date(s.getTime() + durMin * 60000), allDay: false, c: cals[c] });
    };
    const addAll = (c, mo, day, days, title, location = '') => {
      const s = new Date(y, m + mo, day);
      cals[c].singles.push({ title, location, start: s, end: new Date(y, m + mo, day + days), allDay: true, c: cals[c] });
    };
    for (let mo = -2; mo <= 12; mo++) {
      add(0, mo, 3, 8, 0, 60, 'Gym', 'Fitness First');
      add(0, mo, 10, 8, 0, 60, 'Gym', 'Fitness First');
      add(0, mo, 17, 8, 0, 60, 'Gym', 'Fitness First');
      add(2, mo, 6, 19, 30, 120, 'Dinner with Ana', 'Locavore');
      add(0, mo, 12, 14, 0, 45, 'Dentist');
      add(2, mo, 21, 18, 0, 180, 'Birthday drinks');
      add(0, mo, 24, 10, 0, 60, 'Call mum');
      add(0, mo, 15, 9, 30, 30, 'Pay rent');
      add(2, mo, 15, 12, 30, 60, 'Lunch: Ben');
      add(0, mo, 15, 17, 0, 60, 'Haircut');
      add(2, mo, 15, 20, 0, 90, 'Cinema');
    }
    addAll(1, 0, 18, 4, 'Bali trip', 'Ubud');
    addAll(1, 1, 8, 3, 'Singapore', 'Changi');
    addAll(1, 2, 26, 6, 'Japan', 'Kyoto');
    addAll(0, 0, 25, 1, 'Holiday');
    addAll(2, 1, 14, 1, 'Ana’s birthday');
    return cals;
  }

  /* --------------------------------------------------------------- layout */

  // Pick how many columns/rows give each month the biggest, best-shaped card.
  function bestLayout(n, W, H, gap) {
    const ideal = 1.3; // width ÷ height of a nice month card
    let best = { cols: 1, rows: n, score: -1 };
    for (let cols = 1; cols <= n; cols++) {
      const rows = Math.ceil(n / cols);
      if ((cols - 1) * rows >= n) continue; // a whole empty column
      const w = (W - gap * (cols - 1)) / cols;
      const h = (H - gap * (rows - 1)) / rows;
      const fitW = Math.min(w, h * ideal);
      const score = fitW * fitW - (cols * rows - n) * 10;
      if (score > best.score) best = { cols, rows, score };
    }
    return best;
  }

  /* -------------------------------------------------------------- drawing */

  let dayIndex = new Map();

  function visibleMonths() {
    const now = new Date();
    const first = new Date(now.getFullYear(), now.getMonth() + state.offset, 1);
    return Array.from({ length: state.months }, (_, i) => new Date(first.getFullYear(), first.getMonth() + i, 1));
  }

  function gridStart(monthDate) {
    const shift = (monthDate.getDay() - state.weekStart + 7) % 7;
    return addDays(monthDate, -shift);
  }

  function render() {
    const today = startOfDay(new Date());
    state.renderedDay = dayKey(today);
    const months = visibleMonths();

    // Header
    $('todayLabel').textContent = today.toLocaleDateString([], { weekday: 'long', day: 'numeric', month: 'long' });
    const fmt = (d) => d.toLocaleDateString([], { month: 'long', year: 'numeric' });
    $('rangeLabel').textContent = months.length === 1 ? fmt(months[0]) : `${fmt(months[0])} – ${fmt(months[months.length - 1])}`;
    $('monthsSlider').value = state.months;
    $('monthsOut').textContent = state.months;
    renderStatus();
    $('legend').innerHTML = state.calendars.map((c, i) =>
      `<span><button class="sw" data-i="${i}" style="--c:${c.color}" title="${state.interactive ? 'Change colour' : ''}" aria-label="${esc(c.name)} colour"></button>${esc(c.name)}</span>`).join('');

    // Events for the whole visible range
    const from = gridStart(months[0]);
    const lastMonth = months[months.length - 1];
    const to = new Date(lastMonth.getFullYear(), lastMonth.getMonth() + 1, 1);
    dayIndex = byDay(eventsBetween(from, to));

    // Grid shape
    const box = grid.getBoundingClientRect();
    const gap = parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--gap')) || 18;
    const narrow = window.innerWidth < 700;
    const { cols, rows } = narrow ? { cols: 1, rows: months.length } : bestLayout(months.length, box.width, box.height, gap);
    grid.style.gridTemplateColumns = `repeat(${cols}, minmax(0, 1fr))`;
    grid.style.gridTemplateRows = narrow ? '' : `repeat(${rows}, minmax(0, 1fr))`;
    grid.style.overflowY = narrow ? 'auto' : '';
    if (narrow) grid.style.gridAutoRows = '420px';

    // Weekday names
    const dowNames = Array.from({ length: 7 }, (_, i) =>
      new Date(2024, 0, 7 + ((i + state.weekStart) % 7)).toLocaleDateString([], { weekday: 'short' }));

    const html = [];
    for (const m of months) {
      const isCurrent = m.getFullYear() === today.getFullYear() && m.getMonth() === today.getMonth();
      const start = gridStart(m);
      const nextMonth = new Date(m.getFullYear(), m.getMonth() + 1, 1);
      const weeks = Math.ceil(((nextMonth - start) / DAY) / 7 - 1e-9);
      html.push(`<section class="month${isCurrent ? ' current' : ''}">`);
      html.push(`<h2><span class="mname">${m.toLocaleDateString([], { month: 'long' })}</span><span class="yr">${m.getFullYear()}</span></h2>`);
      html.push(`<div class="dow">${dowNames.map((n) => `<span>${n}</span>`).join('')}</div>`);
      html.push(`<div class="days" style="grid-template-rows: repeat(${weeks}, minmax(0, 1fr))">`);
      for (let i = 0; i < weeks * 7; i++) {
        const d = addDays(start, i);
        const other = d.getMonth() !== m.getMonth();
        const cls = ['day'];
        if (other) cls.push('other');
        if (d.getDay() === 0 || d.getDay() === 6) cls.push('weekend');
        if (!other && d < today) cls.push('past');
        if (!other && d.getTime() === today.getTime()) cls.push('today');
        let evs = '';
        if (!other) {
          const list = dayIndex.get(dayKey(d)) || [];
          evs = list.map(({ ev, continued }) => {
            const time = ev.allDay || continued ? '' : `<b>${shortTime(ev.start)}</b>`;
            return `<div class="ev${ev.allDay || continued ? ' allday' : ''}" style="--c:${ev.c.color}"><i></i>${time}${esc(ev.title)}</div>`;
          }).join('');
        }
        html.push(`<div class="${cls.join(' ')}" data-day="${other ? '' : d.getTime()}"><span class="num">${d.getDate()}</span><div class="evs">${evs}</div></div>`);
      }
      html.push('</div></section>');
    }
    grid.innerHTML = html.join('');

    // Tiny cells → dots instead of text. Then trim overflowing days to "+N more".
    grid.classList.remove('compact');
    const probe = grid.querySelector('.day:not(.other) .evs');
    if (probe && probe.clientHeight < 34) grid.classList.add('compact');
    if (!grid.classList.contains('compact')) grid.querySelectorAll('.day:not(.other) .evs').forEach(fitCell);
  }

  function fitCell(evs) {
    if (evs.scrollHeight <= evs.clientHeight + 1) return;
    const chips = [...evs.children];
    const limit = evs.getBoundingClientRect().bottom - 15; // leave a line for "+N more"
    let shown = 0;
    for (const c of chips) {
      if (c.getBoundingClientRect().bottom <= limit) shown++;
      else break;
    }
    chips.slice(shown).forEach((c) => { c.style.display = 'none'; });
    const more = document.createElement('div');
    more.className = 'more';
    more.textContent = `+${chips.length - shown} more`;
    evs.appendChild(more);
  }

  function renderStatus() {
    const el = $('status');
    const bits = [];
    if (state.demo) bits.push('Sample events');
    else if (state.fetchedAt) {
      bits.push(`Updated ${new Date(state.fetchedAt).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })}`);
    }
    if (state.errors.length) bits.push(`<span class="err">${esc(state.errors[0])}</span>`);
    if (inApp && !state.interactive) bits.push('Calendar icon in the menu bar → slider &amp; options');
    el.innerHTML = bits.join('<br>');

    const banner = $('banner');
    if (inApp && state.demo) {
      banner.hidden = false;
      banner.innerHTML = 'These are <b>sample events</b>. To show your own Google Calendar: click the calendar icon in the menu bar → <b>Set Google Calendar link…</b>';
    } else if (!inApp) {
      banner.hidden = false;
      banner.innerHTML = '<b>Backdrop</b> turns your Google Calendar into a live Mac wallpaper. This web preview uses sample events — drag the <b>Months</b> slider below. <a href="guide.html">How to set it up on your Mac →</a>';
    } else {
      banner.hidden = true;
    }
  }

  function esc(s) {
    return String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  }

  /* ------------------------------------------------------- day popover */

  function showDay(dayEl) {
    const t = Number(dayEl.dataset.day);
    if (!t) return;
    const d = new Date(t);
    const list = dayIndex.get(dayKey(d)) || [];
    const pop = $('pop');
    const items = list.map(({ ev }) => {
      let when;
      if (ev.allDay) {
        const lastDay = addDays(ev.end, -1);
        when = lastDay > ev.start ? `All day · ${longDate(ev.start)} – ${longDate(lastDay)}` : 'All day';
      } else {
        const sameDay = dayKey(ev.start) === dayKey(ev.end) || ev.end - startOfDay(ev.end) === 0 && ev.end - ev.start <= DAY;
        when = sameDay ? `${longTime(ev.start)} – ${longTime(ev.end)}` : `${longDate(ev.start)} ${longTime(ev.start)} – ${longDate(ev.end)} ${longTime(ev.end)}`;
      }
      return `<div class="item" style="--c:${ev.c.color}"><div class="t"><i></i>${esc(ev.title)}</div>` +
        `<div class="sub">${esc(when)}</div>` +
        (ev.location ? `<div class="sub">📍 ${esc(ev.location)}</div>` : '') +
        (state.calendars.length > 1 ? `<div class="sub">${esc(ev.c.name)}</div>` : '') + '</div>';
    }).join('');
    pop.innerHTML = `<h3>${esc(d.toLocaleDateString([], { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' }))}</h3>` +
      (items || '<div class="empty">Nothing planned.</div>') +
      `<button class="add" data-day="${t}">+ Add event in Google Calendar</button>`;
    pop.hidden = false;

    const r = dayEl.getBoundingClientRect();
    const pw = pop.offsetWidth, ph = pop.offsetHeight;
    let x = r.right + 8, y = r.top;
    if (x + pw > window.innerWidth - 12) x = r.left - pw - 8;
    if (x < 12) x = 12;
    if (y + ph > window.innerHeight - 12) y = window.innerHeight - ph - 12;
    pop.style.left = `${x}px`;
    pop.style.top = `${Math.max(12, y)}px`;
  }

  grid.addEventListener('click', (e) => {
    if (!state.interactive) return;
    const dayEl = e.target.closest('.day:not(.other)');
    if (dayEl) { e.stopPropagation(); showDay(dayEl); }
  });
  document.addEventListener('click', (e) => {
    if (!e.target.closest('#pop')) $('pop').hidden = true;
  });

  /* ------------------------------------------------- adding events */

  // The wallpaper can only *read* your calendar, so "add" opens Google
  // Calendar's own new-event page with the date filled in (9–10 am).
  function newEventURL(d) {
    const p = (n) => String(n).padStart(2, '0');
    const ymd = `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}`;
    return `https://calendar.google.com/calendar/render?action=TEMPLATE&dates=${ymd}T090000/${ymd}T100000`;
  }
  function openURL(url) {
    if (inApp) post({ type: 'open', url });
    else window.open(url, '_blank', 'noopener');
  }
  $('pop').addEventListener('click', (e) => {
    const btn = e.target.closest('.add');
    if (btn) { openURL(newEventURL(new Date(Number(btn.dataset.day)))); $('pop').hidden = true; }
  });

  /* ------------------------------------------------- picking colours */

  let pickingIndex = -1;
  $('legend').addEventListener('click', (e) => {
    const sw = e.target.closest('.sw');
    if (!sw || !state.interactive) return;
    e.stopPropagation();
    pickingIndex = Number(sw.dataset.i);
    const cal = state.calendars[pickingIndex];
    const input = $('colorPick');
    input.value = /^#[0-9a-f]{6}$/i.test(cal.color) ? cal.color : '#6c8cff';
    input.click(); // opens the Mac's colour picker
  });
  $('colorPick').addEventListener('input', (e) => {
    const cal = state.calendars[pickingIndex];
    if (!cal) return;
    state.colorOverrides[cal.name] = e.target.value;
    post({ type: 'color', name: cal.name, color: e.target.value });
    applyColors();
    render();
  });

  /* ------------------------------------------------------- on-page controls */

  function setView(v, fromPage) {
    if (v.months != null) state.months = Math.max(1, Math.min(12, Math.round(v.months)));
    if (v.offset != null) state.offset = Math.round(v.offset);
    if (v.weekStart != null) state.weekStart = v.weekStart;
    if (fromPage) post({ type: 'view', months: state.months, offset: state.offset });
    $('pop').hidden = true;
    render();
  }

  $('monthsSlider').addEventListener('input', (e) => setView({ months: Number(e.target.value) }, true));
  $('prev').addEventListener('click', () => setView({ offset: state.offset - 1 }, true));
  $('next').addEventListener('click', () => setView({ offset: state.offset + 1 }, true));
  $('todayBtn').addEventListener('click', () => setView({ offset: 0 }, true));
  $('doneBtn').addEventListener('click', () => post({ type: 'done' }));
  $('themeSel').addEventListener('change', (e) => { setTheme(e.target.value); post({ type: 'theme', theme: state.theme }); });
  document.addEventListener('keydown', (e) => {
    if (!state.interactive) return;
    if (e.key === 'Escape') { if (!$('pop').hidden) $('pop').hidden = true; else post({ type: 'done' }); }
    if (e.key === 'ArrowLeft') setView({ offset: state.offset - 1 }, true);
    if (e.key === 'ArrowRight') setView({ offset: state.offset + 1 }, true);
  });

  function setInteractive(on) {
    state.interactive = !!on;
    document.body.classList.toggle('interactive', state.interactive);
    $('controls').hidden = !state.interactive;
    if (!state.interactive) $('pop').hidden = true;
    renderStatus();
  }

  /* --------------------------------------------- API the Mac app calls */

  window.Backdrop = {
    // data = { calendars: [{ ics, name?, color? }], fetchedAt, errors: [] }
    setData(data) {
      state.errors = data.errors || [];
      state.fetchedAt = data.fetchedAt || Date.now();
      if (data.calendars) {
        if (data.calendars.length === 0) {
          state.demo = true;
          state.calendars = demoCalendars();
        } else {
          if (!window.ICAL) {
            state.errors = ['Couldn’t load the calendar reader (offline?) — will retry.'];
          } else {
            const parsed = [];
            data.calendars.forEach((c, i) => {
              try { parsed.push(parseCalendar(c, i)); }
              catch (e) { state.errors.push(`Couldn’t read calendar ${i + 1}: ${e.message}`); }
            });
            if (parsed.length) { state.calendars = parsed; state.demo = false; }
          }
        }
      }
      applyColors();
      render();
    },
    setTheme,
    // map = { "Calendar name": "#hex", … } — colours you picked yourself
    setColors(map) {
      state.colorOverrides = map || {};
      applyColors();
      render();
    },
    setStatus(s) {
      if (s.errors) state.errors = s.errors;
      if (s.fetchedAt) state.fetchedAt = s.fetchedAt;
      renderStatus();
    },
    setView: (v) => setView(v, false),
    setInteractive,
    setInsets(ins) {
      const root = document.documentElement.style;
      for (const k of ['top', 'bottom', 'left', 'right']) if (ins[k] != null) root.setProperty(`--${k}`, `${ins[k]}px`);
      render();
    },
    hasICAL: () => !!window.ICAL,
  };

  /* ------------------------------------------------------------- start up */

  state.calendars = demoCalendars();
  setInteractive(state.interactive);
  // In a plain browser, ?theme=sunset picks a theme (handy for sharing the demo).
  const urlTheme = new URLSearchParams(location.search).get('theme');
  setTheme(urlTheme || 'auto');
  // When the Mac switches light/dark, "auto" needs fresh colours.
  window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', () => { applyColors(); render(); });

  let resizeTimer;
  window.addEventListener('resize', () => { clearTimeout(resizeTimer); resizeTimer = setTimeout(render, 120); });

  // Once a minute: redraw if the date changed (midnight), refresh "updated" text.
  setInterval(() => {
    if (dayKey(new Date()) !== state.renderedDay) render();
    else renderStatus();
  }, 60000);

  post({ type: 'ready' });
})();
