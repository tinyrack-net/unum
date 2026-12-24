const { build } = require('esbuild');
const { readFileSync, writeFileSync, mkdirSync } = require('node:fs');
const { join } = require('node:path');

const assets = join(__dirname, '../../app/assets/model');
const dynamicCode = /\b(?:Function|eval)\s*\(/;

async function main() {
  let patched = false, plyPatched = false;
  const result = await build({
    absWorkingDir: __dirname,
    entryPoints: ['viewer.js'],
    bundle: true,
    minify: true,
    write: false,
    banner: { js: '/*! Unum: modified BlendLoader SDNA constructor for CSP. See NOTICES.txt. */' },
    plugins: [{
      name: 'static-sdna-constructor',
      setup(build) {
        // Three r187 silently discards Blender's PLY faces with >4 corners.
        build.onLoad({ filter: /[\\/]PLYLoader\.js$/ }, ({path}) => {
          const original = readFileSync(path, 'utf8');
          const marker = 'if ( vertex_indices.length === 3 ) {';
          if (original.split(marker).length !== 2) throw Error('Review upstream PLY triangulation');
          const contents = original.replace(marker, `if (vertex_indices.length > 4) {
            for (let j = 2; j < vertex_indices.length; j++) {
              buffer.indices.push(vertex_indices[0], vertex_indices[j-1], vertex_indices[j]);
              if (texcoord && texcoord.length === 2 * vertex_indices.length) {
                for (const k of [0, j-1, j]) buffer.faceVertexUvs.push(texcoord[k*2],texcoord[k*2+1]);
              }
            }
          } else ${marker}`).replace(/if \( vertex_indices.length === 4 \) \{\s+buffer.faceVertexColors/,
            'for (let j=3; j<vertex_indices.length; j++) { buffer.faceVertexColors');
          plyPatched = true;
          return {contents,loader:'js'};
        });
        build.onLoad({ filter: /plugin-blend-importer[\\/]dist[\\/]threejs\.mjs$/ }, ({ path }) => {
          // Never compile names from a .blend file as JavaScript.
          const original = readFileSync(path, 'utf8');
          const code = 'Function("function " + jsName + "(){}; return " + jsName)()';
          if (original.split(code).length !== 2) throw Error('Review upstream constructor changes');
          const contents = original.replace(code, 'Object.defineProperty(function(){}, "name", {value:jsName})');
          if (dynamicCode.test(contents)) throw Error('Unexpected dynamic evaluation in importer');
          patched = true;
          return { contents, loader: 'js' };
        });
      },
    }],
  });
  if (!plyPatched) throw Error('PLY patch was not applied');
  if (!patched) throw Error('Blend importer CSP patch was not applied');
  const bundle = result.outputFiles[0];
  if (dynamicCode.test(bundle.text)) throw Error('Unexpected dynamic evaluation in viewer');
  mkdirSync(assets, { recursive: true });
  writeFileSync(join(assets, 'viewer.js'), bundle.contents);
}

main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
