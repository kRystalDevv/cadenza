'use strict';

const form = document.querySelector('#transfer');
const filesInput = document.querySelector('#files');
const passwordInput = document.querySelector('#password');
const send = document.querySelector('#send');
const status = document.querySelector('#status');
const progress = document.querySelector('#progress');
const results = document.querySelector('#results');

function upload(file, password) {
  return new Promise((resolve) => {
    const request = new XMLHttpRequest();
    request.open('POST', '/upload');
    request.setRequestHeader('X-Cadenza-Password', password);
    request.setRequestHeader('X-Cadenza-Name', encodeURIComponent(file.name));
    request.upload.onprogress = (event) => {
      if (event.lengthComputable) progress.value = event.loaded / event.total;
    };
    request.onload = () => resolve({
      status: request.status,
      message: request.status >= 500 && request.status !== 507
        ? 'Upload failed. Check that Cadenza is still open and the session is active.'
        : request.responseText || 'Upload failed.'
    });
    request.onerror = () => resolve({
      status: 0,
      message: 'Could not reach Cadenza. Check Wi-Fi and the active session.'
    });
    request.send(file);
  });
}

form.addEventListener('submit', async (event) => {
  event.preventDefault();
  const files = Array.from(filesInput.files);
  const password = passwordInput.value.trim().toUpperCase();
  if (!files.length || !password || send.disabled) return;

  send.disabled = filesInput.disabled = passwordInput.disabled = true;
  results.replaceChildren();
  status.textContent = 'Checking the session…';

  try {
    const session = await fetch('/session', {
      method: 'POST', headers: { 'X-Cadenza-Password': password }
    });
    if (!session.ok) {
      status.textContent = session.status === 401
        ? 'Check the session password shown in Cadenza.'
        : 'Start a new transfer in Cadenza, then open its current URL.';
      return;
    }

    let added = 0;
    let skipped = 0;
    let failed = 0;
    progress.hidden = false;
    progress.max = 1;
    for (const [i, file] of files.entries()) {
      status.textContent = `Uploading ${i + 1} of ${files.length} · ${file.name}`;
      progress.value = 0;
      const result = !file.size || file.size > 1024 ** 3
        ? { status: 400, message: 'Choose a file up to 1 GB that is not empty.' }
        : await upload(file, password);
      if (result.status === 201) added++;
      else if (result.status === 409) skipped++;
      else failed++;
      const item = document.createElement('li');
      item.textContent = `${file.name} · ${result.message}`;
      results.append(item);
    }
    status.textContent = `${added} added, ${skipped} skipped, ${failed} failed.`;
  } catch {
    status.textContent = 'Could not reach Cadenza. Check Wi-Fi and the active session.';
  } finally {
    progress.hidden = true;
    send.disabled = filesInput.disabled = passwordInput.disabled = false;
  }
});
