import { downloadArtifact } from '@electron/get'
import { extract } from '@electron-internal/extract-zip'
import { cp, mkdir, rename, rm } from 'node:fs/promises'
import { resolve } from 'node:path'
import { createRequire } from 'node:module'

const require = createRequire(import.meta.url)
const dir = resolve('out/Nirux-win32-x64')
const archive = await downloadArtifact({
  version: require('electron/package.json').version,
  artifactName: 'electron', arch: 'x64', platform: 'win32',
  checksums: require('electron/checksums.json')
})
await rm(dir, { recursive: true, force: true })
await mkdir(dir, { recursive: true })
await extract(archive, { dir })
await rename(dir + '/electron.exe', dir + '/Nirux.exe')
await rm(dir + '/resources/default_app.asar', { force: true })
const root = dir + '/resources/app/'
for (const path of ['dist', 'package.json', ...['lib', 'package.json', 'LICENSE', 'prebuilds/win32-x64']
  .map(file => 'node_modules/node-pty/' + file)]) {
  await cp(path, root + path, { recursive: true, filter: file => !file.endsWith('.pdb') })
}
await cp('../../LICENSE', root + 'LICENSE')
for (const file of ['@xterm/xterm/LICENSE', '@xterm/addon-fit/LICENSE', 'qrcode/license',
  'qrcode/node_modules/pngjs/LICENSE', 'dijkstrajs/LICENSE.md']) {
  await cp('node_modules/' + file, root + 'notices/' + file.replaceAll('/', '-'))
}
console.log(dir + '/Nirux.exe')
