'use strict';
const $ = selector => document.querySelector(selector);
const $$ = selector => Array.from(document.querySelectorAll(selector));
const paths = {
  grid:'M3 3h7v7H3z M14 3h7v7h-7z M3 14h7v7H3z M14 14h7v7h-7z',
  camera:'M3 6h12v12H3z M15 10l6-4v12l-6-4',
  users:'M3 21v-2a6 5 0 0 1 12 0v2 M5 7a4 4 0 1 0 8 0 4 4 0 1 0-8 0M16 4q6 3 0 7m2 4q4 1 3 6',
  shield:'M12 2 3 6v5q1 7 9 11 8-4 9-11V6z M8 12l3 3 5-6',
  history:'M3 5v6h6 M3 11a9 9 0 1 1 1 5 M12 7v5l3 2',
  server:'M3 3h18v7H3z M3 14h18v7H3z M7 6.5h1 M7 17.5h1',
  user:'M4 21q0-7 8-7t8 7M8 7a4 4 0 1 0 8 0 4 4 0 1 0-8 0',
  screen:'M2 4h20v13H2z M12 17v4 M7 21h10',
  exit:'M10 3H4v18h6 M9 12h12m-5-5 5 5-5 5',
  menu:'M3 6h18M3 12h18M3 18h18',
  search:'M3 10a7 7 0 1 0 14 0 7 7 0 1 0-14 0 M15 15l6 6',
  reset:'M3 9h6M3 9V3 M3 9a9 9 0 1 1 0 6',
  refresh:'M3 9h6M3 9V3M3 9a9 9 0 0 1 17-1M21 15h-6m6 0v6m0-6a9 9 0 0 1-17 1',
  plus:'M12 4v16M4 12h16', left:'M15 6l-6 6 6 6', right:'M9 6l6 6-6 6', close:'M6 6l12 12M6 18 18 6',
  down:'M12 3v12m-5-5 5 5 5-5M4 16v5h16v-5', play:'M8 5l11 7-11 7z',
  edit:'M4 16 17 3l4 4L8 20l-5 1zM14 6l4 4'
};
const svg = key => '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="' + paths[key] + '"/></svg>';
const esc = value => String(value ?? '').replace(/[&<>"']/g, c => '&#' + c.charCodeAt(0) + ';');
const filters = $('#filters'), player = $('#player'), video = $('video'), editor = $('#editor');
let state, route, generation = 0, currentClip = 0;
const cameraName = id => state.cameras.find(c => c.id === id)?.name || '–';
const dateTime = sec => sec == null ? 'Unknown date' : new Date(sec * 1000).toLocaleString('en-GB', {
  timeZone: state.user.timezone, day:'2-digit', month:'2-digit', year:'numeric',
  hour:'2-digit', minute:'2-digit', second:'2-digit'
});
const mb = bytes => (bytes / 1048576).toLocaleString('en-GB', {maximumFractionDigits:1}) + ' MB';
const button = (label, action, icon, cls='') =>
  '<button class="' + cls + '" data-action="' + action + '">' + (icon ? svg(icon) : '') + esc(label) + '</button>';
const empty = (icon,title,hint,extra='') => '<div class="empty"><div class="seal">' + svg(icon) + '</div><h2>' +
  esc(title) + '</h2><p>' + esc(hint) + '</p>' + extra + '</div>';
function notice(message='', good=false) {
  $('#notice').textContent = message;
  $('#notice').classList.toggle('good',good);
}
function heading(subtitle, controls='') {
  $('h1').textContent = $('nav a[aria-current]').textContent;
  $('#subtitle').textContent = subtitle;
  $('#tools').innerHTML = controls;
  document.title = $('h1').textContent + ' · NVR Viewer';
}
function menu(open) {
  $('#sidebar').classList.toggle('open',open);
  $('#menu').setAttribute('aria-expanded',String(open));
  if (open) $('nav a').focus();
}
$$('[data-icon]').forEach(node => node.insertAdjacentHTML('afterbegin', svg(node.dataset.icon)));
$('#menu').onclick = () => menu(true);
document.addEventListener('keydown', e => {
  if (e.key === 'Escape' && $('#sidebar').classList.contains('open')) {menu(false); $('#menu').focus();}
});
document.addEventListener('click', e => {
  if (!e.target.closest('aside,#menu') || e.target.closest('a')) menu(false);
  if (e.target.closest('[data-close]')) e.target.closest('dialog').close();
});
$('#logout').onclick = async () => {
  try { await channel('logout'); location.replace('/'); } catch (e) {notice(e.message);}
};
function options(select, choices) {
  const prior = select.value;
  select.length = 1;
  for (const [label,value] of choices) select.add(new Option(label,value));
  select.value = prior;
  if (select.selectedIndex < 0) select.selectedIndex = 0;
}
const gallery = $('#gallery'), more = $('#more'), loadMore = $('#loadMore');
let appliedFilters, loading = false, pageRequest;
const dayOptions = {weekday:'long',day:'numeric',month:'long',year:'numeric'};
const calendar = new Intl.DateTimeFormat('en-GB',{...dayOptions,timeZone:'UTC'});
const collapsedDays = new Set();
let dayFormat, timeFormat, dateTimer, today, yesterday;
const near = new Set(), queued = new Set();
let batch, batchTimer;
const browsing = () => route === 'archive' && !document.hidden && !player.open && !editor.open;

const pageObserver = new IntersectionObserver(entries => {
  if (entries.some(entry => entry.isIntersecting) && browsing()) appendPage();
}, {rootMargin:'450px 0px'});
const previewObserver = new IntersectionObserver(entries => {
  for (const {target, isIntersecting} of entries) {
    if (isIntersecting && target.isConnected) {
      near.add(target);
      queuePreview(target);
    } else {
      near.delete(target);
      queued.delete(target);
    }
  }
}, {rootMargin:'600px 0px'});

function clearArchive() {
  pageObserver.disconnect();
  previewObserver.disconnect();
  clearTimeout(dateTimer);
  batch?.abort();
  near.clear();
  queued.clear();
  gallery.replaceChildren();
  more.hidden = true;
}

async function load(refresh, data) {
  const version = ++generation;
  loading = true;
  pageObserver.disconnect();
  pageRequest = null;
  try {
    const result = await channel(refresh ? 'refresh' : 'list', {...data, page:'1'});
    if (generation !== version) return;
    const user = result.user;
    $('#administration').hidden = user.role !== 'admin';
    $('.avatar').textContent = user.name[0].toUpperCase();
    $('#identity').innerHTML = esc(user.name) + '<small>' + (user.role === 'admin' ? 'Administrator' : 'Viewer') + '</small>';
    const links = $$('nav a').filter(a => !a.closest('[hidden]'));
    const current = links.find(a => a.hash === location.hash) || links[0];
    links.forEach(a => a.removeAttribute('aria-current'));
    current.setAttribute('aria-current','page');
    const inArchive = current.hash === '#archive';
    $('#archive').hidden = !inArchive;
    $('#settings').hidden = inArchive;
    appliedFilters = data;
    if (inArchive) {
      const same = route === 'archive' && result.snapshot === state.snapshot && state.items.length > 0;
      route = 'archive';
      if (same) {
        result.page = state.page;
        result.items = state.items;
      }
      archive(result, same);
    } else {
      clearArchive();
      route = current.hash.slice(1);
      state = result;
      await settings(version);
    }
  } catch (e) {
    if (generation === version) notice(e.message);
  } finally {
    if (generation === version) {
      loading = false;
      if (route === 'archive') updateMore();
    }
  }
}
function reload(refresh=false, data=Object.fromEntries(new FormData(filters))) {
  notice();
  return load(refresh, data);
}
function archive(result, same=false) {
  state = result;
  heading('Video archive · ' + state.user.timezone,button('Refresh','refresh','refresh'));
  const cams = state.cameras;
  options(filters.elements.camera, cams.map(c => [c.name,c.id]));
  if (filters.elements.ext.length === 1) options(filters.elements.ext,
    ['mp4','mkv','webm','mov','avi','ts','m4v','h264','hevc'].map(e => [e.toUpperCase(),e]));
  const relevant = cams.filter(c => !filters.elements.camera.value || filters.elements.camera.value === c.id);
  const updated = Math.max(0,...relevant.map(c => c.updated || 0));
  const pending = relevant.some(c => c.count == null);
  const failed = relevant.filter(c => c.error);
  if (failed.length) notice(failed.map(c => c.name + ' · ' + c.error).join(' / '));
  $('#sync').textContent = pending ? 'Scanning cameras…' : updated ? 'Last scan ' + dateTime(updated) : '';
  $('#count').textContent = state.total.toLocaleString('en-GB') + (state.total === 1 ? ' recording' : ' recordings');
  if (same) {
    updateDates();
    retryPreviews(true);
    return;
  }
  if (player.open) player.close();
  const prior = new Map($$('#gallery .clip').map(node => [node.dataset.recording,node]));
  clearArchive();
  if (!cams.length) {
    const canAdd = state.user.role === 'admin';
    gallery.innerHTML = empty('camera','No cameras available',canAdd ?
      'Add a camera and connect it to its recording folder on an SMB or NFS share.' :
      'No cameras have been assigned to your account yet.',canAdd ? button('Add camera','camera_new','plus','primary') : '');
  } else if (!state.items.length) {
    gallery.innerHTML = empty('grid',pending ? 'Scanning the archive' : 'No recordings found',
      pending ? 'This page will update automatically.' : 'Check your filters and the camera status.');
  } else {
    const timeZone = state.user.timezone;
    dayFormat = new Intl.DateTimeFormat('en-GB',{timeZone,year:'numeric',month:'numeric',day:'numeric'});
    updateDates();
    timeFormat = new Intl.DateTimeFormat('en-GB',{timeZone,hour:'2-digit',minute:'2-digit',second:'2-digit'});
    appendClips(0,prior);
  }
}

// Use a UTC midnight as a calendar key for the account's day. Subtracting
// 24 hours directly from the recording would be wrong on some DST changes.
function calendarDay(ms) {
  const values = Object.fromEntries(dayFormat.formatToParts(ms).map(p => [p.type,p.value]));
  return Date.UTC(+values.year,+values.month - 1,+values.day);
}
function dayTitle(label) {
  if (label === today) return label + ' (Today)';
  if (label === yesterday) return label + ' (Yesterday)';
  return label;
}
function updateDates() {
  const now = Date.now();
  const day = calendarDay(now);
  const label = calendar.format(day);
  if (today !== label) {
    today = label;
    yesterday = calendar.format(day - 86400000);
    for (const section of gallery.querySelectorAll('.recording-day')) {
      section.querySelector('.day-toggle span').textContent = dayTitle(section.dataset.day);
    }
  }
  clearTimeout(dateTimer);
  dateTimer = setTimeout(updateDates,60000 - now % 60000);
}

function recordingDay(label, index) {
  const day = document.createElement('section');
  day.className = 'recording-day';
  day.dataset.day = label;
  const id = 'day-clips-' + index;
  day.innerHTML = '<h2><button type="button" class="day-toggle" aria-controls="' + id + '">' +
    svg('right') + '<span>' + esc(dayTitle(label)) + '</span></button></h2><div class="day-clips" id="' + id + '"></div>';
  const toggle = day.querySelector('.day-toggle');
  const clips = day.querySelector('.day-clips');
  function update() {
    clips.hidden = collapsedDays.has(label);
    toggle.setAttribute('aria-expanded', String(!clips.hidden));
  }
  toggle.onclick = () => {
    if (clips.hidden) collapsedDays.delete(label);
    else collapsedDays.add(label);
    update();
  };
  update();
  return day;
}

function appendClips(start, prior) {
  let day = gallery.lastElementChild;
  for (let i=start; i<state.items.length; i++) {
    const f = state.items[i];
    const label = f.timestamp == null ? 'Unknown date' : calendar.format(calendarDay(f.timestamp * 1000));
    if (day?.dataset.day !== label) {
      day = recordingDay(label, i);
      gallery.append(day);
    }
    const node = prior?.get(f.id) || document.createElement('button');
    if (!node.dataset.recording) {
      node.className = 'clip';
      node.dataset.recording = f.id;
      node.dataset.camera = f.camera;
      node.innerHTML = '<div class="preview"><span>Loading preview…</span><strong>' +
        esc(f.ext.toUpperCase()) + '</strong><div class="play">' + svg('play') + '</div></div><div class="info"><div class="name">' +
        svg('camera') + esc(cameraName(f.camera)) + '</div><div class="meta"><time></time><span>' +
        mb(f.size) + '</span></div></div>';
    }
    node.dataset.item = i;
    node.querySelector('time').textContent = f.timestamp == null ? 'Unknown time' : timeFormat.format(f.timestamp * 1000);
    node.querySelector('.preview span')?.removeAttribute('data-failed');
    day.lastElementChild.append(node);
    previewObserver.observe(node);
  }
}

function updateMore(error) {
  pageObserver.disconnect();
  more.hidden = state.pages <= 1;
  $('#progress').textContent = error || state.items.length.toLocaleString('en-GB') + ' of ' + state.total.toLocaleString('en-GB') + ' recordings';
  loadMore.hidden = state.page >= state.pages;
  loadMore.disabled = false;
  loadMore.textContent = error ? 'Retry' : 'Load more';
  if (!error && !loadMore.hidden && browsing()) pageObserver.observe(more);
}

function appendPage() {
  if (pageRequest) return pageRequest;
  if (loading || route !== 'archive' || state.page >= state.pages) return;
  pageObserver.disconnect();
  loadMore.disabled = true;
  loadMore.textContent = 'Loading…';
  const version = generation;
  const page = state.page + 1;
  const params = {...appliedFilters, page:String(page), snapshot:state.snapshot};
  pageRequest = channel('list',params).then(result => {
    if (version !== generation) return;
    if (result.snapshot !== state.snapshot || result.page !== page) {
      // The server returns a fresh first page when the index or access changes.
      archive(result);
      return false;
    }
    const start = state.items.length;
    state.items.push(...result.items);
    state.page = page;
    appendClips(start);
    return true;
  }).catch(e => {
    if (version !== generation) return;
    if (player.open) $('#playstatus').textContent = e.message;
    return e.message;
  }).then(outcome => {
    if (version !== generation) return false;
    pageRequest = null;
    updateMore(typeof outcome === 'string' ? outcome : '');
    return outcome === true;
  });
  return pageRequest;
}
loadMore.onclick = appendPage;

function queuePreview(node) {
  if (!browsing() || !node.querySelector('.preview span:not([data-failed])')) return;
  queued.add(node);
  if (!batch && !batchTimer) batchTimer = setTimeout(fetchPreviews,40);
}
function retryPreviews(retryFailed=false) {
  for (const node of near) {
    if (retryFailed) node.querySelector('.preview span')?.removeAttribute('data-failed');
    queuePreview(node);
  }
}
async function fetchPreviews() {
  batchTimer = null;
  batch = new AbortController();
  try {
    while (queued.size && browsing()) {
      const pending = [...queued].slice(0,24);
      pending.forEach(node => queued.delete(node));
      // A day may have closed while its previews were waiting for a batch.
      const nodes = pending.filter(node => !node.closest('[hidden]'));
      if (!nodes.length) continue;
      const params = Object.fromEntries(nodes.map(n => [n.dataset.recording,n.dataset.camera]));
      try {
        const {images,more} = await channel('previews',params,batch.signal);
        if (batch.signal.aborted) break;
        for (const node of nodes) {
          const label = node.querySelector('.preview span');
          const result = images[node.dataset.recording];
          if (!label || !node.isConnected) continue;
          if (!result && more && Object.keys(images).length) {
            if (near.has(node)) queuePreview(node);
            continue;
          }
          if (result?.jpeg) {
            const image = new Image();
            image.alt = '';
            image.src = 'data:image/jpeg;base64,' + result.jpeg;
            label.replaceWith(image);
            previewObserver.unobserve(node);
            near.delete(node);
            queued.delete(node);
          } else if (result?.failed || !result) {
            label.textContent = 'No preview';
            label.dataset.failed = 'true';
            queued.delete(node);
          } else label.textContent = 'Generating preview…';
        }
      } catch {
        if (batch.signal.aborted) break;
        for (const node of nodes) {
          const label = node.querySelector('.preview span');
          if (label) label.textContent = 'Preview unavailable';
        }
      }
    }
  } finally {
    batch = null;
    if (queued.size && browsing()) batchTimer = setTimeout(fetchPreviews,40);
  }
}
window.addEventListener('preview-change',() => retryPreviews());
function resumeArchive() {
  if (!browsing() || loading) return;
  retryPreviews();
  if (!pageRequest) updateMore();
}
player.addEventListener('close', resumeArchive);
editor.addEventListener('close', resumeArchive);
filters.onsubmit = e => {e.preventDefault(); reload();};
filters.onreset = () => setTimeout(() => reload(),0);
filters.onchange = e => {if (e.target.type !== 'search') reload();};
$('#archive').onclick = e => {
  const node = e.target.closest('[data-item]');
  if (node) play(Number(node.dataset.item));
};
$('#previous').onclick = () => play(currentClip - 1);
$('#next').onclick = () => play(currentClip + 1);
$('#convert').onclick = () => play(currentClip,$('#convert').dataset.mode !== 'convert');
video.onended = () => {if ($('#autoplay').checked && !$('#next').disabled) play(currentClip + 1);};
player.onclose = () => playback.stop();
async function play(i, convert) {
  if (i === state.items.length && (!await appendPage() || !player.open || i !== currentClip + 1)) return;
  const f = state.items[i];
  if (!f) return;
  currentClip = i;
  $('#videoTitle').textContent = cameraName(f.camera) + ' · ' + dateTime(f.timestamp);
  $('#filename').textContent = f.name + ' · ' + mb(f.size);
  $('#previous').disabled = i === 0;
  $('#next').disabled = i === state.items.length - 1 && state.page >= state.pages;
  const camera = state.cameras.find(c => c.id === f.camera);
  const transcode = convert ?? (camera?.playback === 'convert');
  $('#convert').dataset.mode = transcode ? 'convert' : 'original';
  $('#convert').textContent = transcode ? 'Play original' : 'Compatibility mode';
  if (!player.open) player.showModal();
  playback.start(f,transcode,state.user.download);
}
window.addEventListener('hashchange', () => {editor.close(); player.close(); reload();});
window.addEventListener('pageshow', event => {if (event.persisted) location.reload();});
document.addEventListener('DOMContentLoaded', () => reload(true));
