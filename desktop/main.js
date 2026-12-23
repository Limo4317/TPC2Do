// TPC2Do desktop shell: serves the bundled web app on a fixed localhost port (a fixed origin keeps local lists).
const { app, BrowserWindow, shell, dialog } = require('electron');
const http = require('http'), fs = require('fs'), path = require('path');
const PORT = 47821, ROOT = path.join(__dirname, 'app');
const TYPES = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.png': 'image/png', '.mp3': 'audio/mpeg', '.webmanifest': 'application/manifest+json' };
const server = http.createServer((req, res) => {
  let p; try { p = decodeURIComponent(new URL(req.url, 'http://x').pathname); } catch (e) { res.writeHead(400); return res.end(); }
  const file = path.join(ROOT, p === '/' ? 'index.html' : p);
  if (!file.startsWith(ROOT + path.sep)) { res.writeHead(403); return res.end(); }
  fs.readFile(file, (err, data) => {
    if (err) { res.writeHead(404); return res.end(); }
    res.writeHead(200, { 'Content-Type': TYPES[path.extname(file)] || 'application/octet-stream' }); res.end(data);
  });
});
function open() {
  const origin = 'http://127.0.0.1:' + PORT;
  const win = new BrowserWindow({ width: 1280, height: 860, autoHideMenuBar: true });
  win.webContents.setWindowOpenHandler(({ url }) => {
    if (url.startsWith(origin)) return { action: 'allow' };
    if (/^https?:/.test(url)) shell.openExternal(url);
    return { action: 'deny' };
  });
  win.loadURL(origin + '/');
}
if (!app.requestSingleInstanceLock()) app.quit();
else {
  app.on('second-instance', () => { const w = BrowserWindow.getAllWindows()[0]; if (w) { if (w.isMinimized()) w.restore(); w.focus(); } });
  app.whenReady().then(() => {
    server.on('error', e => { dialog.showErrorBox('TPC2Do', 'Port ' + PORT + ' is in use: ' + e.message); app.quit(); });
    server.listen(PORT, '127.0.0.1', open);
  });
  app.on('window-all-closed', () => app.quit());
}
