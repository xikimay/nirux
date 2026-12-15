import { contextBridge, ipcRenderer } from 'electron'

contextBridge.exposeInMainWorld('nirux', {
  call: (action, ...args) => ipcRenderer.invoke('action', action, ...args),
  input: (...args) => ipcRenderer.send('input', ...args),
  resize: (...args) => ipcRenderer.send('resize', ...args),
  onState: fn => ipcRenderer.on('state', (_, data) => fn(data)),
  onData: fn => ipcRenderer.on('data', (_, ...args) => fn(...args))
})

