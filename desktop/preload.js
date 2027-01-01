// The only bridge between the page and the computer: the live backup file.
const { contextBridge, ipcRenderer } = require('electron');
contextBridge.exposeInMainWorld('tpcDesk', {
  read: () => ipcRenderer.invoke('backup:read'),
  write: text => ipcRenderer.invoke('backup:write', text),
  pick: () => ipcRenderer.invoke('backup:pick')
});
