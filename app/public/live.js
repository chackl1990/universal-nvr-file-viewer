'use strict';

const live = (() => {
  const offline = document.getElementById('offline');
  const editor = document.getElementById('editor');
  const encode = new TextEncoder();
  const decode = new TextDecoder('utf-8', { fatal: true });
  let ws, connection, generation, timer, hidden = false, retry = 2;

  function send(data) {
    if (ws?.readyState === WebSocket.OPEN) {
      ws.send(encode.encode(JSON.stringify({ v: 1, generation, ...data })));
    }
  }

  function release() {
    if (generation) send({type: 'release'});
    generation = null;
  }

  function changed() {
    window.dispatchEvent(new Event('library-change'));
  }

  function expired() {
    // Successful TOTP enrollment deliberately ends the session before
    // delivering one-time recovery codes. Let the user finish saving them.
    const login = () => location.replace('/');
    if (editor?.querySelector('pre')) editor.addEventListener('close', login, {once: true});
    else if (editor) login();
  }

  function connect() {
    clearTimeout(timer);
    if (hidden || ws || !window.isSecureContext || !window.WebSocket) return;
    const url = new URL('/live', location.href);
    url.protocol = location.protocol === 'https:' ? 'wss:' : 'ws:';
    const socket = ws = new WebSocket(url);
    socket.binaryType = 'arraybuffer';
    socket.onmessage = event => {
      if (socket !== ws) return;
      let message;
      try { message = JSON.parse(decode.decode(event.data)); }
      catch { return socket.close(); }
      if (message.v !== 1) return socket.close();
      if (message.type === 'hello') {
        if (editor && !message.active) return expired();
        connection = message.connection;
        retry = 2;
        if (offline && !offline.hidden) {
          offline.hidden = true;
          changed();
        }
      } else if (message.type === 'check') {
        if (message.generation !== generation) return;
        if (editor?.open) send({type:'confirm', id:message.id});
        else release();
      } else if (message.type === 'change' && editor) changed();
      else if (message.type === 'previews' && editor) window.dispatchEvent(new Event('preview-change'));
    };
    socket.onclose = event => {
      if (socket !== ws) return;
      ws = connection = null;
      if (event.code === 4001) return expired();
      if (generation && editor?.open) {
        const submit = editor.querySelector('button.primary');
        if (submit) submit.disabled = true;
        const error = editor.querySelector('[role=alert]');
        if (error) error.textContent = 'Connection lost. Check your changes and reopen the record.';
      }
      generation = null;
      if (offline) {
        offline.hidden = false;
        offline.textContent = 'Connection lost. The information shown may be out of date.';
      }
      if (!hidden) {
        timer = setTimeout(connect, (retry + Math.random() * 5) * 1000);
        retry = Math.min(32, retry * 2);
      }
    };
  }

  window.addEventListener('pagehide', () => {
    hidden = true;
    clearTimeout(timer);
    release();
    ws?.close();
    ws = connection = null;
  });
  window.addEventListener('pageshow', () => { hidden = false; connect(); });
  window.addEventListener('online', connect);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) connect(); });
  connect();

  return {
    async reserve(kind, id, rev) {
      if (!connection) throw Error('Connecting. Please try again in a moment.');
      const current = connection;
      const result = await channel('lease', { kind, id, rev: String(rev), connection });
      if (current !== connection) throw Error('Connection lost. Please try again.');
      generation = result.generation;
      return result.lease;
    },
    release
  };
})();
