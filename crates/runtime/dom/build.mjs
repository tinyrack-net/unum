// Reproduce the checked-in QuickJS bundle: npm ci --ignore-scripts && node build.mjs
import { build } from 'esbuild';
import { readFileSync, writeFileSync, existsSync } from 'node:fs';
const result = await build({
  entryPoints: ['document.js'], format: 'iife', globalName: 'projection',
  bundle: true, platform: 'browser', minify: true, metafile: true,
  alias: {'cssomnom/parse': './no-style.js', canvas: './node_modules/linkedom/commonjs/canvas-shim.cjs'},
  outfile: 'projection.js', footer: {js: 'projection.documentFromRows;'},
});
const packages = new Set(Object.keys(result.metafile.inputs)
  .map(path => path.match(/^(.*node_modules\/[^/]+)\//)?.[1]).filter(Boolean));
const licenses = [...packages].sort().map(dir => {
  const {name, version} = JSON.parse(readFileSync(`${dir}/package.json`));
  const file = ['LICENSE', 'LICENSE.txt'].find(f => existsSync(`${dir}/${f}`));
  return `${name} ${version}\n${readFileSync(`${dir}/${file}`, 'utf8').trim()}`;
});
writeFileSync('NOTICES.txt', licenses.join('\n\n').replace(/[ \t]+$/gm, '') + '\n');
