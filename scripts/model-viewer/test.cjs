// Check the offline loader and the generated viewer.
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {readFileSync} = require('node:fs');
const {join} = require('node:path');

const bundle = readFileSync(join(__dirname, '../../app/assets/model/viewer.js'), 'utf8');
test('bundle does not compile file-provided JavaScript', () => {
  assert.doesNotMatch(bundle, /\b(?:Function|eval)\s*\(/);
});

test('offline loaders reject external buffers and image paths', async () => {
  const {loadModel} = await import('./load.js');
  for (const source of [
    {buffers: [{uri: 'https://example.invalid/file.bin', byteLength: 12}]},
    {images: [{uri: '../image.png'}]},
  ]) {
    const bytes = new TextEncoder().encode(JSON.stringify({asset:{version:'2.0'}, ...source}));
    await assert.rejects(loadModel(bytes, 'gltf'), /External model resources are disabled/);
  }
});

test('expanded BLEND limit is inclusive and independent of the transfer limit', async () => {
  const {withinModelLimit} = await import('./load.js');
  assert.equal(withinModelLimit(256 << 20, 'blend'), true);
  assert.equal(withinModelLimit((256 << 20) + 1, 'blend'), false);
  assert.equal(withinModelLimit(32 << 20, 'glb'), true);
  assert.equal(withinModelLimit((32 << 20) + 1, 'glb'), false);
});

test('indexed Blender scenes can cross one million faces but remain bounded', async () => {
  const {sceneMeshCount} = await import('./load.js');
  const scene = (...faces) => ({traverse: visit => faces.forEach(count =>
    visit({isMesh:true, geometry:{index:{count:count * 3}}}))});
  const review = scene(29952, 258864, 499184, 237460);
  assert.equal(sceneMeshCount(review, 'blend'), 4);
  assert.throws(() => sceneMeshCount(review, 'glb'));
  assert.equal(sceneMeshCount(scene(1_500_000), 'blend'), 1);
  assert.throws(() => sceneMeshCount(scene(1_500_000, 1), 'blend'));
  const mesh = {isMesh:true, isInstancedMesh:true, count:2,
    geometry:{attributes:{position:{count:600_000 * 3}}}};
  assert.throws(() => sceneMeshCount({traverse: visit => visit(mesh)}, 'blend'));
});

test('solid fallback preserves mixed materials and material slots', async () => {
  const T = await import('three');
  const {shadeBlankScene} = await import('./load.js');
  const white = new T.MeshBasicMaterial({side:T.DoubleSide});
  const textured = new T.MeshBasicMaterial({map:new T.Texture()});
  const mesh = new T.Mesh(new T.BoxGeometry(), [white, textured]);
  shadeBlankScene(mesh);
  assert.deepEqual(mesh.material, [white, textured]);
  mesh.material = [white, white];
  shadeBlankScene(mesh);
  assert.equal(mesh.material.length, 2);
  assert.equal(mesh.material[0].isMeshStandardMaterial, true);
  assert.equal(mesh.material[0].side, T.DoubleSide);
});
