'use strict';
// NaCl Box with one browser keypair per request. Plain HTTP does not
// authenticate the server delivering the script and challenge key.
const channel = (() => {
  const encode = new TextEncoder();
  const decode = new TextDecoder();
  const join = (...parts) => {
    const bytes = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
    let offset = 0;
    for (const part of parts) { bytes.set(part, offset); offset += part.length; }
    return bytes;
  };
  async function send(action, params = {}, signal) {
    if (!self.nacl || !self.crypto?.getRandomValues) throw Error('Browser encryption is unavailable.');
    const challenge = await fetch('/challenge', {headers: {'X-Request': '1'}, signal});
    if (!challenge.ok) throw Error('Connection failed.');
    const {id, key} = await challenge.json();
    const pair = nacl.box.keyPair();
    const shared = nacl.box.before(Uint8Array.from(atob(key), c => c.charCodeAt(0)), pair.secretKey);
    const nonce = nacl.randomBytes(24);
    const data = encode.encode(JSON.stringify({type: 'request', id, action, params}));
    const body = join(pair.publicKey, nonce, nacl.box.after(data, nonce, shared));
    const response = await fetch('/request', {
      method: 'POST', headers: {'Content-Type': 'application/octet-stream'}, body, signal
    });
    if (!response.ok && response.status !== 429) throw Error('Request rejected. Check the address and reload the page.');
    const reader = response.body.getReader();
    let buffer = new Uint8Array(0), seq = 0;
    async function take(size) {
      // Copy each fragment once, even when a batch of JPEGs spans many HTTP chunks.
      const result = new Uint8Array(size);
      let offset = 0;
      while (offset < size) {
        if (!buffer.length) {
          const {done, value} = await reader.read();
          if (done) throw Error('Transfer interrupted.');
          buffer = value;
        }
        const count = Math.min(buffer.length, size - offset);
        result.set(buffer.subarray(0,count),offset);
        offset += count;
        buffer = buffer.subarray(count);
      }
      return result;
    }
    const number = bytes => new DataView(bytes.buffer, bytes.byteOffset, 4).getUint32(0);
    async function next() {
      const length = number(await take(4));
      if (length < 92 || length > 4194304) throw Error('Invalid response length.');
      const frame = await take(length);
      const plain = nacl.box.open.after(frame.subarray(24), frame.subarray(0, 24), shared);
      if (!plain || decode.decode(plain.subarray(0, 48)) !== id || number(plain.subarray(48)) !== seq++) {
        throw Error('Could not verify the response.');
      }
      return plain.subarray(52);
    }
    const result = JSON.parse(decode.decode(await next()));
    if (result.expired && self.document) location.replace('/');
    if (result.error) throw Error(result.error);
    if (action !== 'media') return result;
    return {result, next, cancel: () => reader.cancel()};
  }
  return send;
})();
