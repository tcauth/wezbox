'use strict';
let locator = '';
async function refresh() {
  try {
    const response = await fetch('/status', {cache: 'no-store', credentials: 'omit', redirect: 'error'});
    if (!response.ok) throw new Error('Unavailable');
    const status = await response.json();
    document.getElementById('target').textContent = 'Target: ' + status.target;
    document.getElementById('code').textContent = status.code;
    document.getElementById('state').textContent = 'Approval: ' + status.state;
    document.getElementById('deadline').textContent = 'Expires: ' + status.expiresAt;
    if (locator !== status.approvalUrl) {
      locator = status.approvalUrl;
      const canvas = document.getElementById('qr');
      canvas.hidden = !locator;
      if (!locator) { setTimeout(refresh, 1000); return; }
      const qr = qrcode(0, 'M'); qr.addData(locator); qr.make();
      const context = canvas.getContext('2d');
      const size = qr.getModuleCount(), cell = Math.max(2, Math.floor(320 / (size + 8)));
      canvas.width = canvas.height = (size + 8) * cell;
      context.fillStyle = '#ffffff'; context.fillRect(0, 0, canvas.width, canvas.height);
      context.fillStyle = '#000000';
      for (let y = 0; y < size; y++) for (let x = 0; x < size; x++)
        if (qr.isDark(y, x)) context.fillRect((x + 4) * cell, (y + 4) * cell, cell, cell);
    }
    if (['pending', 'issuing'].includes(status.state)) setTimeout(refresh, 1000);
  } catch { document.getElementById('state').textContent = 'The native helper closed this approval page.'; }
}
refresh();
