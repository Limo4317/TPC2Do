// TPC2Do desktop shell: serves the bundled web app on a fixed localhost port (a fixed origin keeps local lists).
const { app, BrowserWindow, shell, dialog, ipcMain } = require('electron');
const http = require('http'), fs = require('fs'), path = require('path');
const PORT = 47821, ROOT = path.join(__dirname, 'app');
const TYPES = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.png': 'image/png', '.mp3': 'audio/mpeg', '.webmanifest': 'application/manifest+json' };
const server = http.createServer((req, res) => {
  let u, p; try { u = new URL(req.url, 'http://x'); p = decodeURIComponent(u.pathname); } catch (e) { res.writeHead(400); return res.end(); }
  if (p === '/oauth') return oauthBack(u, res);
  const file = path.join(ROOT, p === '/' ? 'index.html' : p);
  if (!file.startsWith(ROOT + path.sep)) { res.writeHead(403); return res.end(); }
  fs.readFile(file, (err, data) => {
    if (err) { res.writeHead(404); return res.end(); }
    res.writeHead(200, { 'Content-Type': TYPES[path.extname(file)] || 'application/octet-stream' }); res.end(data);
  });
});
const origin = 'http://127.0.0.1:' + PORT;
let win = null, loginUntil = 0;                 // a login is only accepted shortly after it was started in the app

// The normal browser lands here after GitHub/Discord. Only the one-time code is passed on; it is useless
// without the secret that stays inside the app (PKCE).
function oauthBack(u, res) {
  const code = u.searchParams.get('code') || '';
  if (!win || Date.now() > loginUntil || !/^[\w-]{8,200}$/.test(code)) { res.writeHead(400, { 'Content-Type': TYPES['.html'] }); return res.end('<p>Login expired or failed. Please start it again in TPC2Do.</p>'); }
  loginUntil = 0;
  win.loadURL(origin + '/?code=' + code); if (win.isMinimized()) win.restore(); win.focus();
  res.writeHead(200, { 'Content-Type': TYPES['.html'] }); res.end('<p>Signed in. You can close this tab and go back to TPC2Do.</p>');
}
function external(url) {
  if (!/^https?:/.test(url)) return;
  if (/authorize|oauth/i.test(url)) loginUntil = Date.now() + 10 * 60000;
  shell.openExternal(url);
}
/* live backup: the page only gets "read", "write" and "choose folder" for this one file */
const BACKUP = 'tpc2do-live-backup.json';
const cfgFile = () => path.join(app.getPath('userData'), 'backup-folder.json');
function backupDir() { try { return JSON.parse(fs.readFileSync(cfgFile(), 'utf8')).dir; } catch (e) { return path.join(app.getPath('documents'), 'TPC2Do'); } }
function mine(e) { if (!win || e.sender !== win.webContents || !e.senderFrame.url.startsWith(origin + '/')) throw new Error('not allowed'); }
ipcMain.handle('backup:read', async e => { mine(e); try { return await fs.promises.readFile(path.join(backupDir(), BACKUP), 'utf8'); } catch (x) { if (x.code === 'ENOENT') return null; throw x; } });
ipcMain.handle('backup:write', async (e, text) => {
  mine(e); const dir = backupDir(), file = path.join(dir, BACKUP);
  await fs.promises.mkdir(dir, { recursive: true });
  await fs.promises.writeFile(file + '.tmp', String(text), 'utf8'); await fs.promises.rename(file + '.tmp', file);   // never leaves half a file
});
ipcMain.handle('backup:pick', async e => {
  mine(e); const r = await dialog.showOpenDialog(win, { defaultPath: backupDir(), properties: ['openDirectory', 'createDirectory'] });
  if (r.canceled || !r.filePaths[0]) { return null; }
  fs.writeFileSync(cfgFile(), JSON.stringify({ dir: r.filePaths[0] })); return r.filePaths[0];
});
function open() {
  win = new BrowserWindow({ width: 1280, height: 860, autoHideMenuBar: true, webPreferences: { preload: path.join(__dirname, 'preload.js') } });
  win.webContents.setWindowOpenHandler(({ url }) => {
    if (url.startsWith(origin)) return { action: 'allow' };
    external(url);
    return { action: 'deny' };
  });
  // the app window never leaves the app, so nobody gets stuck on a page without a back button
  win.webContents.on('will-navigate', (e, url) => { if (!url.startsWith(origin + '/')) { e.preventDefault(); external(url); } });
  win.on('closed', () => { win = null; });
  win.loadURL(origin + '/');
}
if (!app.requestSingleInstanceLock()) app.quit();
else {
  app.on('second-instance', () => { const w = BrowserWindow.getAllWindows()[0]; if (w) { if (w.isMinimized()) w.restore(); w.focus(); } });
  app.setAppUserModelId('io.github.limo4317.tpc2do');   // needed for Windows notifications
  app.whenReady().then(() => {
    server.on('error', e => { dialog.showErrorBox('TPC2Do', 'Port ' + PORT + ' is in use: ' + e.message); app.quit(); });
    server.listen(PORT, '127.0.0.1', open);
  });
  app.on('window-all-closed', () => app.quit());
}
