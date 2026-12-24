# Model viewer bundle

Run from the repository root with Node.js and npm:

```sh
npm ci --ignore-scripts --prefix scripts/model-viewer
node scripts/model-viewer/build.cjs
node --test scripts/model-viewer/test.cjs
```

The build bundles `scripts/model-viewer/viewer.js` into `app/assets/model/viewer.js`.
Keep `NOTICES.txt` beside the generated asset. Do not stage `node_modules`.

The importer normally compiles Blender SDNA names with `Function`. The build
substitutes a static constructor and sets its name as data. If the upstream
entry or constructor changes, review the patch rather than allowing `unsafe-eval`
in the iframe CSP. Packed images use FileReader data URLs instead of blob URLs
so the sandbox can keep its data-only image policy. The 256 MiB BLEND budget
is for the already expanded scene, not the original 32 MiB file transfer.

Pin exact versions in `package.json` and update the lockfile together. On upgrades,
refresh `app/assets/model/NOTICES.txt` from `three/LICENSE`, the importer's
`dist/threejs.mjs` headers, Apache License 2.0, `src/js-blend/license.md` and
`dist/dependencies-three.txt` (the `/three` entry, not the full plugin).
Preserve the modification notice. esbuild is a build tool, not a runtime asset.

The build also extends r187 PLYLoader's triangle/quad path with a triangle
fan for larger faces, including the per-corner UVs and face colors. Verify
convex n-gons after upgrades; concave faces may need triangulation on export.
