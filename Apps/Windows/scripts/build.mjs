import { build } from 'esbuild'
import { chmod, copyFile, mkdir } from 'node:fs/promises'

if (process.platform === 'darwin') {
  await chmod(`node_modules/node-pty/prebuilds/darwin-${process.arch}/spawn-helper`, 0o755)
}
await mkdir('dist', { recursive: true })
const common = { bundle: true, legalComments: 'eof' }
await Promise.all([
  build({ ...common, entryPoints: ['src/main.mjs', 'src/preload.mjs'], platform: 'node',
    format: 'cjs', outExtension: { '.js': '.cjs' }, outdir: 'dist', external: ['electron', 'node-pty'] }),
  build({ ...common, entryPoints: ['ui/app.mjs'], outfile: 'dist/app.js' }),
  copyFile('ui/index.html', 'dist/index.html'),
  copyFile('../../Resources/AppIcon.png', 'dist/icon.png')
])
