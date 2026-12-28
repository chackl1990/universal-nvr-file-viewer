'use strict';

const playback = (() => {
  const video = document.querySelector('#player video');
  const download = document.querySelector('#download');
  const status = document.querySelector('#playstatus');
  let workers, current;
  try {
    workers = navigator.serviceWorker;
    workers?.register('/worker.js').catch(() => {});
  } catch { /* Browser policy can disable access to service workers. */ }

  function stop() {
    current?.controller.abort();
    current = null;
    video.onerror = null;
    video.pause();
    video.removeAttribute('src');
    video.load();
    download.onclick = null;
    download.hidden = true;
    status.textContent = '';
  }

  // Only short-lived, session-bound URLs reach the native browser APIs.
  // Never assemble a complete recording in JavaScript or put it in a cache.
  async function streamURL(clip, mode) {
    const {id, camera} = clip.file;
    const {url} = await channel('stream_link', {id, camera, mode}, clip.controller.signal);
    if (!/^\/stream\/[a-f0-9]{48}$/.test(url)) throw Error('Invalid stream address.');
    return url;
  }

  async function save(clip) {
    download.disabled = true;
    try {
      const url = await streamURL(clip,'download');
      if (current !== clip) return;
      const link = document.createElement('a');
      link.download = clip.file.name;
      link.href = url;
      link.click();
    } catch (e) {
      if (current === clip) status.textContent = e.message;
    } finally {
      if (current === clip) download.disabled = false;
    }
  }

  async function play(clip, worker) {
    const {file, mode} = clip;
    const transcode = mode === 'convert';
    status.textContent = transcode ? 'FFmpeg is converting this recording. Seeking is unavailable in this mode.' : '';
    try {
      const source = worker ? '/media/' + mode + '/' + file.camera + '/' + file.id : await streamURL(clip,mode);
      if (current !== clip) return;
      video.onerror = () => {
        if (current !== clip) return;
        // A controller may be stale or may have failed to intercept a Range request.
        if (worker && video.error?.code !== MediaError.MEDIA_ERR_DECODE) {
          video.onerror = null;
          play(clip,false);
          return;
        }
        status.textContent = transcode ? 'Conversion failed. Check the recording and camera connection.' :
          'Playback failed. Check the source or try compatibility mode.';
      };
      video.src = source;
      await video.play();
    } catch (e) {
      if (current !== clip || e.name === 'AbortError' || video.error) return;
      if (e.name === 'NotAllowedError') {
        video.muted = true;
        video.play().catch(() => { if (current === clip) status.textContent = 'Press Play to start the recording.'; });
      } else status.textContent = e.message;
    }
  }

  function start(file, convert, canDownload) {
    stop();
    const clip = current = {file, mode:convert ? 'convert' : 'play', controller:new AbortController()};
    if (canDownload) {
      download.hidden = download.disabled = false;
      download.onclick = () => save(clip);
    }
    // Never wait on serviceWorker.ready. It can remain pending indefinitely.
    play(clip, workers?.controller?.state === 'activated');
  }

  window.addEventListener('pagehide', stop);
  return {start, stop};
})();
