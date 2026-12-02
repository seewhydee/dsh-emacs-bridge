// dsh-emacs-bridge — build the standalone MathJax renderer worker.
// Copyright (C) 2026  Chong Yidong <cyd@stupidchicken.com>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.
//
// `tsdown` cleans `lib/` on every host build, so this runs after both tsdown
// passes and is part of `pnpm build` and its Makefile fallback.  The output is
// deliberately CommonJS: `mathjax-full` is CommonJS, and the package's
// `"type": "module"` would make a `.js` name load as ESM.
//
// The build also checks the bundle's input inventory.  A future import could
// silently pull in a second library (and its license) without anyone noticing;
// every bundled input must come from this package's `src/` or `mathjax-full`.

import { createHash } from 'node:crypto'
import { readFile, rm } from 'node:fs/promises'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { build } from 'esbuild'

const packageDir = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const output = resolve(packageDir, 'lib/latex-render.cjs')

/** The MathJax version actually bundled, for the artifact's own notice. */
const mathjaxVersion = JSON.parse(
  await readFile(join(packageDir, 'node_modules/mathjax-full/package.json'), 'utf8'),
).version

/** Whether a bundled input belongs to this package or to MathJax. */
function isExpectedInput(input) {
  return input.startsWith('src/') || input.includes('/mathjax-full/') || input.startsWith('node_modules/mathjax-full/')
}

const result = await build({
  absWorkingDir: packageDir,
  entryPoints: ['src/latex-render.ts'],
  outfile: output,
  bundle: true,
  platform: 'node',
  format: 'cjs',
  target: 'node22',
  minify: true,
  metafile: true,
  logLevel: 'warning',
  banner: {
    js: `/*! dsh-emacs-bridge LaTeX worker; bundles MathJax ${mathjaxVersion} (Apache-2.0). See THIRD_PARTY_NOTICES. */`,
  },
})

const inputs = Object.keys(result.metafile.inputs)
const foreign = inputs.filter(input => !isExpectedInput(input))
if (foreign.length > 0) {
  // Remove the artifact: a failed build must not leave a file that make would
  // then treat as an up-to-date output.
  await rm(output, { force: true })
  console.error(`latex-render: unexpected bundled inputs (update THIRD_PARTY_NOTICES with their licenses):`)
  for (const input of foreign) console.error(`  ${input}`)
  process.exitCode = 1
} else {
  const bytes = await readFile(output)
  const sha256 = createHash('sha256').update(bytes).digest('hex')
  console.log(`latex-render: lib/latex-render.cjs ${bytes.length} bytes, sha256 ${sha256}, ${inputs.length} bundled inputs`)
}
