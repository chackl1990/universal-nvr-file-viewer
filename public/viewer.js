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
let state, route, generation = 0, currentClip = 0, worker;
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
async function load(page=1, refresh=false) {
  const version = ++generation;
  const data = Object.fromEntries(new FormData(filters));
  const result = await channel(refresh ? 'refresh' : 'list', {...data, page:String(page)});
  if (generation !== version) return;
  state = result;
  const user = state.user;
  $('#administration').hidden = user.role !== 'admin';
  $('.avatar').textContent = user.name[0].toUpperCase();
  $('#identity').innerHTML = esc(user.name) + '<small>' + (user.role === 'admin' ? 'Administrator' : 'Viewer') + '</small>';
  const links = $$('nav a').filter(a => !a.closest('[hidden]'));
  const current = links.find(a => a.hash === location.hash) || links[0];
  links.forEach(a => a.removeAttribute('aria-current'));
  current.setAttribute('aria-current','page');
  route = current.hash.slice(1);
  $('#archive').hidden = route !== 'archive';
  $('#settings').hidden = route === 'archive';
  if (route === 'archive') archive(version);
  else await settings(version);
}
function reload(page=1, refresh=false) {
  notice();
  return load(page,refresh).catch(e => notice(e.message));
}
function archive(version) {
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
  $('#gallery').innerHTML = state.items.map((f,i) =>
    '<button class="clip" data-item="' + i + '"><div class="preview"><span>Loading preview…</span><strong>' +
    esc(f.ext.toUpperCase()) + '</strong><div class="play">' + svg('play') + '</div></div><div class="info"><div class="name">' +
    svg('camera') + esc(cameraName(f.camera)) + '</div><div class="meta"><time>' + esc(dateTime(f.timestamp)) + '</time><span>' +
    mb(f.size) + '</span></div></div></button>').join('');
  if (!cams.length) {
    const canAdd = state.user.role === 'admin';
    $('#gallery').innerHTML = empty('camera','No cameras available',canAdd ?
      'Add a camera and connect it to its recording folder on an SMB or NFS share.' :
      'No cameras have been assigned to your account yet.',canAdd ? button('Add camera','camera_new','plus','primary') : '');
  } else if (!state.items.length) {
    $('#gallery').innerHTML = empty('grid',pending ? 'Scanning the archive' : 'No recordings found',
      pending ? 'This page will update automatically.' : 'Check your filters and the camera status.');
  }
  $('#pagination').innerHTML = state.pages > 1 ?
    (state.page > 1 ? button('Back','back','left') : '') + 'Page ' + state.page + ' of ' + state.pages +
    (state.page < state.pages ? button('Next','forward','right') : '') : '';
  previews(version);
}
async function previews(version) {
  const nodes = $$('.preview');
  const pending = nodes.map((node,i) => [node,state.items[i]]);
  let index = 0;
  async function fetchNext() {
    while (version === generation && index < pending.length) {
      const [node,f] = pending[index++];
      try {
        const {jpeg,failed} = await channel('preview',{camera:f.camera,id:f.id});
        if (jpeg) {
          const image = new Image();
          image.alt = '';
          image.src = 'data:image/jpeg;base64,' + jpeg;
          node.querySelector('span').replaceWith(image);
        } else node.querySelector('span').textContent = failed ? 'No preview' : 'Generating preview…';
      } catch { node.querySelector('span').textContent = 'Preview unavailable'; }
    }
  }
  await Promise.all([fetchNext(),fetchNext()]);
}
filters.onsubmit = e => {e.preventDefault(); reload();};
filters.onreset = () => setTimeout(() => reload(),0);
filters.onchange = e => {if (e.target.type !== 'search') reload();};
$('#archive').onclick = e => {
  const node = e.target.closest('[data-item]');
  if (node) play(Number(node.dataset.item));
};
$('#previous').onclick = () => play(currentClip - 1);
$('#next').onclick = () => play(currentClip + 1);
$('#convert').onclick = () => play(currentClip,true);
video.onended = () => {if ($('#autoplay').checked && !$('#next').disabled) play(currentClip + 1);};
video.onerror = () => {if (video.hasAttribute('src')) $('#playstatus').textContent = 'Playback failed. Check the source or try compatibility mode.';};
player.onclose = () => {video.pause(); video.removeAttribute('src'); video.load();};
async function play(i, convert=false) {
  const f = state.items[i];
  if (!f) return;
  currentClip = i;
  $('#videoTitle').textContent = cameraName(f.camera) + ' · ' + dateTime(f.timestamp);
  $('#filename').textContent = f.name + ' · ' + mb(f.size);
  $('#previous').disabled = i === 0;
  $('#next').disabled = i === state.items.length - 1;
  $('#download').hidden = !state.user.download;
  const path = '/' + f.camera + '/' + f.id;
  $('#download').href = '/media/download' + path;
  $('#download').download = f.name;
  const transcode = convert || !['mp4','m4v','webm','mov'].includes(f.ext);
  $('#convert').disabled = transcode;
  $('#playstatus').textContent = transcode ? 'FFmpeg is converting this recording. Seeking is unavailable in this mode.' : '';
  if (!player.open) player.showModal();
  try {
    await worker;
    if (!navigator.serviceWorker?.controller) throw Error('Playback requires an active service worker. Reload the page.');
    video.src = '/media/' + (transcode ? 'convert' : 'play') + path;
    await video.play();
  } catch (e) {
    if (e.name === 'NotAllowedError') {video.muted = true; video.play().catch(() => {});}
    else if (e.name !== 'AbortError') $('#playstatus').textContent = e.message + ' · For codec errors, try compatibility mode.';
  }
}
window.addEventListener('hashchange', () => {editor.close(); player.close(); reload();});
window.addEventListener('pageshow', event => {if (event.persisted) location.reload();});
document.addEventListener('DOMContentLoaded', () => {
  if ('serviceWorker' in navigator) worker = navigator.serviceWorker.register('/worker.js').then(() => navigator.serviceWorker.ready).catch(() => null);
  reload(1,true);
});
