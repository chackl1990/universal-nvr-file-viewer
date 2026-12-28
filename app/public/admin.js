'use strict';
let overview, context = {};
const tag = (text,warn=false) => '<span class="tag' + (warn ? ' warn' : '') + '">' + esc(text) + '</span>';
const row = (title,detail,actions='',status='') =>
  '<div class="row"><div><strong>' + esc(title) + '</strong><p>' + esc(detail) + '</p></div>' + status +
  '<div class="actions">' + actions + '</div></div>';
const list = rows => '<div class="list">' + rows.join('') + '</div>';
const card = (title,body) => '<div class="panel card"><h2>' + esc(title) + '</h2>' + body + '</div>';
const field = (label,name,value='',options='',hint='') => '<label>' + esc(label) +
  '<input name="' + name + '" value="' + esc(value) + '" ' + options + '>' +
  (hint ? '<small>' + esc(hint) + '</small>' : '') + '</label>';
const pair = (a,b) => '<div class="pair">' + a + b + '</div>';
const select = (label,name,choices,value) => '<label>' + esc(label) + '<select name="' + name + '">' +
  Object.entries(choices).map(([v,t]) => '<option value="' + esc(v) + '"' + (value === v ? ' selected' : '') + '>' +
  esc(t) + '</option>').join('') + '</select></label>';
const check = (label,name,yes=false,value='1') => '<label class="check"><input type="checkbox" name="' +
  name + '" value="' + esc(value) + '"' + (yes ? ' checked' : '') + '>' + esc(label) + '</label>';
const password = field('Your current password','current_password','','type="password" autocomplete="current-password" required');
const newPassword = optional => {
  const options = 'type="password" autocomplete="new-password" minlength="10" maxlength="256" ' + (optional ? '' : 'required');
  return pair(field('New password','password','',options,optional ? 'Leave blank to keep the current password.' : 'At least 10 characters.'),
    field('Confirm password','confirm','',options));
};
const timezone = zone => field('Time zone','timezone',zone || state.user.timezone,'required', 'IANA time zone, e.g. Europe/Vienna');
const kinds = {soft:'Block new sign-ins',hard:'Block all access',allow:'Exempt from IP blocks'};
const username = id => overview.users.find(u => u.id === id)?.name || (id ? 'Deleted account' : 'System');
const edit = (kind,i) => button('Edit',kind + '_edit:' + i,'edit');
const del = (kind,i) => button('Remove',kind + '_delete:' + i,null,'danger');
async function settings(version) {
  const data = await channel('overview');
  if (version !== generation) return;
  overview = data;
  const {users,sessions,rules,events} = data;
  const view = $('#settings');
  switch (route) {
    case 'cameras':
      heading('Folders and filename patterns · Read-only access',button('Add camera','camera_new','plus','primary'));
      view.innerHTML = state.cameras.length ? list(state.cameras.map((c,i) =>
        row(c.name, c.protocol.toUpperCase() + ' · ' + [c.host,c.share,c.folder].filter(Boolean).join(' / ') +
          ' · ' + c.format + ' · ' + c.timezone + (c.failed ? ' · ' + c.failed + ' without previews' : '') +
          (c.error ? ' · ' + c.error : ''),edit('camera',i)+del('camera',i),
          tag(c.error ? 'Check connection' : c.count == null ? 'Scanning…' : c.count + (c.count === 1 ? ' recording' : ' recordings'),!!c.error)))) :
        empty('camera','No cameras yet','Add a camera to scan its recording folder.');
      break;
    case 'users':
      heading('Accounts, camera access and download permissions',button('Add user','user_new','plus','primary'));
      view.innerHTML = list(users.map((u,i) => row(u.name,(u.role === 'admin' ? 'Administrator' : 'Viewer · ' +
        u.cameras.length + (u.cameras.length === 1 ? ' camera' : ' cameras')) + (u.totp ? ' · TOTP' : ''),edit('user',i) +
        (u.id !== state.user.id ? del('user',i) : ''),tag(u.active ? 'Active' : 'Disabled',!u.active))));
      break;
    case 'network':
      heading('Manage individual IP addresses and CIDR networks',button('Add rule','rule_add','plus','primary'));
      view.innerHTML = card('Access control','<p>Five failed attempts block new sign-ins from that address. Exemptions take priority. A password is always required.</p>') +
        (rules.length ? list(rules.map((r,i) => row(r.network,kinds[r.kind]+(r.automatic?' · automatic':''),del('rule',i)))) :
        empty('shield','No IP rules','No addresses are blocked or exempt.'));
      break;
    case 'sessions':
      heading('Active sessions · Times in ' + state.user.timezone,button('Sign out on all my devices','all_mine'));
      view.innerHTML = list(sessions.map((s,i) => row(username(s.user_id) + ' · ' + s.ip,
        s.device + ' · Last active ' + dateTime(s.last) + ' · Expires ' + dateTime(s.expires),
        button('Sign out','revoke:'+i),tag(s.current?'This session':s.online?'Online':'Inactive',!s.online)))) +
        (state.user.role === 'admin' ? card('Sign out all sessions for an account', '<div class="actions">' +
          users.map((u,i) => button(u.name,'revoke_all:'+i)).join('') + '</div>') : '');
      break;
    case 'account':
      heading(state.user.name + ' · ' + state.user.timezone);
      view.innerHTML = '<div class="cards">' + card('Password','<p>Changing your password signs you out on all devices.</p>' +
        button('Change password','password')) + card('Two-factor authentication','<p>Use one-time codes from your authenticator app to protect your account.</p>' +
        (state.user.totp ? button('Disable TOTP','totp_disable') : button('Set up TOTP','totp_begin'))) + '</div>';
      break;
    case 'log':
      heading('Last 100 events · ' + state.user.timezone);
      view.innerHTML = list(events.map(e => row(e.action,dateTime(Date.parse(e.time)/1000) + ' · ' +
        (e.actor === 'local' ? 'Maintenance' : username(e.actor)))));
      break;
    case 'system': {
      heading('Status and diagnostics',button('Refresh','refresh','refresh'));
      const sys = data.system;
      view.innerHTML = '<div class="cards">' + card('Runtime','<p>Ruby ' + esc(sys.ruby) + ' · ' + esc(sys.ffmpeg) +
        '</p><p>Started ' + dateTime(sys.started) + '</p>' +
        (sys.landlock ? tag('Landlock enabled · ABI ' + sys.landlock) : tag('Landlock unavailable · Running without isolation',true))) +
        card('Previews','<p>Every 30 minutes · Sample interval 500 ms</p><p>' + sys.generated + ' generated since startup · Streaming from source</p>') + card('Storage','<p>Data written since startup · ' + mb(sys.writes) +
        '</p><p>Memory in use · ' + mb(sys.rss) + '</p>' + (sys.warning ? tag('Daily write budget exceeded',true) : '')) +
        card('Backups','<p>Use the local maintenance service to create and restore encrypted backups.</p>') +
        '</div>' + card('Database · Read-only view',pair(select('Collection','table',{cameras:'Cameras',users:'Accounts'},'cameras'),
          field('Search','filter','','type="search"')) + '<div id="records"></div>');
      const show = () => {
        const cams = $('[name=table]').value === 'cameras';
        const search = $('[name=filter]').value.toLowerCase();
        $('#records').innerHTML = (cams ? state.cameras : users).map((obj,i) => {
          const text = JSON.stringify(obj,null,2);
          return text.toLowerCase().includes(search) ? '<details><summary>' + esc(obj.name) + '</summary><pre>' +
            esc(text) + '</pre>' + edit(cams?'camera':'user',i) + '</details>' : '';
        }).join('');
      };
      $('[name=table]').onchange = $('[name=filter]').oninput = show;
      show();
      break;
    }
  }
}
function dialog(title,body,action,label='Save',params={}) {
  context = {action,params};
  editor.innerHTML = '<header><h2 id="dialogTitle">' + esc(title) + '</h2><button class="icon" data-close aria-label="Close">' +
    svg('close') + '</button></header><form method="post"><fieldset>' + body + '</fieldset><p role="alert"></p>' +
    '<div class="actions end"><button type="button" data-close>Cancel</button><button class="primary">' +
    esc(label) + '</button></div></form>';
  if (!editor.open) editor.showModal();
  editor.scrollTop = 0;
  editor.querySelector('input:not([type=hidden])')?.focus();
}
function cameraForm(c,params) {
  const protocols = {smb:'SMB',nfs:'NFS'};
  if (state.local) protocols.local = 'Local';
  dialog(c.id?'Edit camera':'Add camera',
    pair(field('Camera name','name',c.name,'required maxlength="80" placeholder="Entrance"'),
      select('Connection','protocol',protocols,c.protocol)) +
    '<div id="remote">' + pair(field('Server','host',c.host,'placeholder="nas.home"'),field('Share / export','share',c.share)) + '</div>' +
    field('Camera folder','folder',c.folder,'placeholder="cameras/entrance"','Relative to the share. Leave blank to use the root folder.') +
    '<fieldset id="smb">' + pair(field('SMB username','username',c.username,'autocomplete="off"'),field('Domain','domain',c.domain)) +
    field('SMB password','password','','type="password" autocomplete="new-password"',
      'Only read access is required. Leave blank to keep the password for the same destination.') +
    (c.id ? check('Clear stored SMB password','clear_password') : '') + '</fieldset>' +
    '<fieldset id="nfs">' + select('NFS version','nfs_version',{'3':'NFSv3','4':'NFSv4'},c.nfs_version) +
    '<details' + ([c.uid,c.gid].some(id => String(id ?? '') !== '') ? ' open' : '') + '><summary>Optional NFS user and group IDs</summary>' +
    '<small>Leave both fields blank for NAS-side user mapping. Each blank field sends 65534. The NAS must allow that identity to list folders and read recordings.</small>' +
    pair(field('UID','uid',c.uid,'inputmode="numeric" placeholder="65534"'),field('GID','gid',c.gid,'inputmode="numeric" placeholder="65534"')) +
    '<small id="nfsRoot" hidden>UID 0 requests root access on the NAS. Keep the export read-only and restricted to this host. Prefer a dedicated reader.</small>' +
    '</details></fieldset><hr>' +
    field('Date and time pattern','format',c.format || '%Y%m%d/%H%M%S','required',
      'Year %Y, month %m, day %d, hour %H, minute %M, second %S. Match paths such as 20261005/063606 without the extension.') +
    field('File types','extensions',c.extensions || 'mp4,mkv','required','Separate extensions with commas.') +
    select('Playback','playback',{original:'Original stream (no conversion)',convert:'Compatibility mode (FFmpeg)'},c.playback || 'original') +
    '<p>Choose compatibility mode only if your browser cannot play this camera’s recordings. Download original always saves the unmodified file.</p>' +
    pair(select('Time in filename','clock',{local:'Local time',utc:'UTC'},c.clock || (c.timezone === 'UTC' ? 'utc':'local')),
      '<div id="camzone">' + timezone(c.clock === 'utc' ? state.user.timezone : c.timezone) + '</div>') +
    '<p>Timestamps and date filters use your account time zone (' + esc(state.user.timezone) + ').</p>' +
    '<hr>' + password + '<button type="button" id="probe">Test connection and timestamp</button>' +
    '<p role="status" id="probeStatus"></p>','camera_save','Save',params);
  const form = $('#editor form');
  const uid = form.elements.uid;
  const showRootWarning = () => { $('#nfsRoot').hidden = !/^0+$/.test(uid.value); };
  uid.addEventListener('input',showRootWarning);
  showRootWarning();
  $('#probe').onclick = async () => {
    if (!form.reportValidity()) return;
    const output = $('#probeStatus');
    const payload = {...Object.fromEntries(new FormData(form)),...params};
    const buttons = Array.from(form.querySelectorAll('button'));
    buttons.forEach(b => b.disabled = true);
    output.textContent = 'Reading the share…';
    try {
      const sample = await channel('camera_test',payload);
      output.textContent = sample.path ? 'Readable · ' + sample.path + ' → ' + dateTime(sample.timestamp) :
        'The folder is readable, but no matching video was found.';
    } catch (e) { output.textContent = e.message; }
    finally { buttons.forEach(b => b.disabled = false); }
  };
  function protocol() {
    const value = form.elements.protocol.value;
    for (const id of ['smb','nfs']) {
      const area = $('#'+id);
      area.hidden = area.disabled = value !== id;
    }
    $('#remote').hidden = value === 'local';
    form.elements.share.placeholder = value === 'smb' ? 'videos' : '/volume1/videos';
    form.elements.host.required = form.elements.share.required = value !== 'local';
  }
  form.elements.clock.onchange = () => {
    const utc = form.elements.clock.value === 'utc';
    $('#camzone').hidden = utc;
    form.elements.timezone.disabled = utc;
  };
  form.elements.clock.onchange();
  form.elements.protocol.onchange = protocol;
  protocol();
}
function userForm(u,params) {
  dialog(u.id?'Edit user':'Add user',
    pair(field('Username','name',u.name,'required autocomplete="off"'),select('Role','role',{viewer:'Viewer',admin:'Administrator'},u.role)) +
    timezone(u.timezone) + check('Account enabled','active',u.active !== false) +
    '<div id="grants"><strong>Camera access</strong>' +
    state.cameras.map(c => check(c.name,'cameras',u.cameras?.includes(c.id),c.id)).join('') +
    check('Download original files','download',u.download) + '</div>' +
    newPassword(!!u.id) + (u.totp ? check('Reset TOTP','reset_totp') : '') +
    '<hr>' + password,'user_save','Save',params);
  const role = $('#editor [name=role]');
  role.onchange = () => {$('#grants').hidden = role.value === 'admin';};
  role.onchange();
}
async function action(key) {
  const [op,n] = key.split(':');
  if (op === 'refresh') return reload(true);
  if (/^(user|camera)_/.test(op)) {
    const kind = op.split('_')[0];
    const obj = (kind === 'user' ? overview.users : state.cameras)[n] || {};
    const params = obj.id ? {id:obj.id,rev:String(obj.rev),lease:await live.reserve(kind,obj.id,obj.rev)} : {};
    if (op.endsWith('_delete')) return dialog('Remove',check('Remove “' + obj.name + '”?','confirmed') +
      (kind === 'camera' ? '<p>This removes the camera settings and local previews. The original recordings stay on the server.</p>' : '') +
      password,op,'Remove',params);
    return kind === 'user' ? userForm(obj,params) : cameraForm(obj,params);
  }
  switch (op) {
    case 'password': return dialog('Change password',newPassword(false)+password,op);
    case 'totp_begin': return dialog('Set up two-factor authentication',password,op,'Next');
    case 'totp_disable': return dialog('Disable TOTP',password,op,'Disable');
    case 'rule_add': return dialog('Add IP rule',select('Rule','kind',kinds,'soft') +
      field('IP address or network','network','','required placeholder="192.0.2.0/24"')+password,op);
    case 'rule_delete': {
      const r = overview.rules[n];
      return dialog('Remove IP rule',check('Remove the rule for '+r.network,'confirmed')+password,op,'Remove',{id:r.id});
    }
    case 'all_mine': case 'revoke': case 'revoke_all': {
      const single = op === 'revoke';
      const target = single ? overview.sessions[n] : op === 'all_mine' ? state.user : overview.users[n];
      const id = single ? target.user_id : target.id;
      return dialog('End sessions',check((single?'End this session for ':'End all sessions for ')+username(id),'confirmed') +
        (id === state.user.id?'':password),single?'revoke':'revoke_all','Sign out',{id:target.id});
    }
  }
}
document.addEventListener('click', event => {
  const b = event.target.closest('[data-action]');
  if (!b) return;
  b.disabled = true;
  action(b.dataset.action).catch(e => notice(e.message)).finally(() => {b.disabled = false;});
});
editor.addEventListener('close', () => {
  live.release();
  editor.replaceChildren();
  context = {};
});
editor.addEventListener('submit',async e => {
  e.preventDefault();
  const form = e.target, submit = form.querySelector('.primary');
  if (submit.disabled) return;
  const {action,params} = context;
  const data = new FormData(form);
  const payload = {...Object.fromEntries(data),...params};
  if (action === 'user_save') payload.cameras = data.getAll('cameras');
  submit.disabled = true;
  form.querySelector('fieldset').disabled = true;
  try {
    const result = await channel(action,payload);
    if (action === 'totp_begin') {
      dialog('Set up your authenticator','<p>Enter this time-based key in your app (SHA-1, 6 digits, 30 seconds), then verify the first code.</p><code>' +
        esc(result.secret) + '</code>' + field('Verification code','code','','required autocomplete="one-time-code"') + password,'totp_enable','Enable');
      return;
    }
    if (result.codes) {
      editor.innerHTML = '<h2>Recovery codes</h2><p>Save these codes somewhere safe now. Each code works once.</p><pre>' +
        esc(result.codes.join('\n')) + '</pre><a href="/">Sign in again</a>';
      return;
    }
    editor.close();
    if (['password','totp_disable'].includes(action)) return location.replace('/');
    if (action === 'camera_save' && route === 'archive') location.hash = 'cameras';
    else {
      await reload();
      if (!$('#notice').textContent) notice('Changes saved.',true);
    }
  } catch (error) {
    form.querySelector('[role=alert]').textContent = error.message;
    form.querySelector('fieldset').disabled = false;
    submit.disabled = false;
  }
});
let delayed, changedWhileBusy = false;
function checkForChanges() {
  if (!changedWhileBusy || document.hidden || player.open || editor.open) return;
  changedWhileBusy = false;
  if (['archive','cameras'].includes(route)) reload(false,appliedFilters);
}
window.addEventListener('library-change',() => {
  changedWhileBusy = true;
  if (!delayed) delayed = setTimeout(() => {delayed = null; checkForChanges();},800);
});
player.addEventListener('close',checkForChanges);
editor.addEventListener('close',checkForChanges);
document.addEventListener('visibilitychange', () => {
  if (!document.hidden && state && !editor.open && !player.open) {
    changedWhileBusy = false;
    reload(false,appliedFilters);
  }
});
