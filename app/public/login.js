'use strict';
const form = document.querySelector('form');
const notice = document.querySelector('[role=alert]');
const fields = form.querySelector('fieldset');
const action = location.pathname === '/setup' ? 'setup' : 'login';
let challenge = '';
if (window.nacl && window.crypto?.getRandomValues && typeof channel === 'function') {
  fields.disabled = false;
} else {
  notice.textContent = 'Browser encryption is unavailable. Enable JavaScript and reload the page.';
}
form.addEventListener('submit', async event => {
  event.preventDefault();
  if (fields.disabled) return;
  const data = Object.fromEntries(new FormData(form));
  const label = fields.querySelector('[data-pending]');
  const original = label.textContent;
  fields.disabled = true;
  notice.textContent = '';
  const pending = setTimeout(() => { label.textContent = label.dataset.pending; }, 300);
  try {
    const result = await channel(action, {...data, challenge});
    if (result.challenge) {
      challenge = result.challenge;
      fields.innerHTML = `
        <label>Verification code or recovery code<input name="code" autocomplete="one-time-code" required></label>
        <button class="primary"><span aria-live="polite" data-pending="Verifying…">Verify</span></button>
        <a href="/">Back</a>`;
      fields.disabled = false;
      fields.querySelector('input').focus();
    } else location.replace('/');
  } catch (error) {
    label.textContent = original;
    for (const input of form.querySelectorAll('input[type=password],input[name=code]')) input.value = '';
    notice.textContent = error.message;
    fields.disabled = false;
    if (challenge) {
      fields.querySelector('button').disabled = true;
      notice.textContent += ' Please sign in again.';
    }
  } finally {
    clearTimeout(pending);
  }
});
