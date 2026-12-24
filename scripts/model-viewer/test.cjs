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
