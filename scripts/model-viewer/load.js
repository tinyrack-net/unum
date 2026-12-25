import * as T from 'three';
import {GLTFLoader} from 'three/addons/loaders/GLTFLoader.js';
import {OBJLoader} from 'three/addons/loaders/OBJLoader.js';
import {PLYLoader} from 'three/addons/loaders/PLYLoader.js';
import {STLLoader} from 'three/addons/loaders/STLLoader.js';
import {FBXLoader} from 'three/addons/loaders/FBXLoader.js';
import {BlendLoader} from '@threepipe/plugin-blend-importer/three';

const MiB = 1024 * 1024;
const maxExpanded = 96 * MiB;
const maxVertices = 3_000_000;
const maxIndices = 9_000_000;
const decoder = new TextDecoder();

function check(ok) {
  if (!ok) throw Error('Invalid or oversized model');
}

function offline() {
  throw Error('External model resources are disabled');
}

function budget(limit) {
  return size => {
    check(Number.isSafeInteger(size) && size >= 0 && size <= limit);
    limit -= size;
  };
}

function inline(uri, pattern) {
  if (typeof uri !== 'string' || !pattern.test(uri)) offline();
  const data = atob(uri.slice(uri.indexOf(',') + 1));
  const bytes = new Uint8Array(data.length);
  for (let i = 0; i < data.length; i++) bytes[i] = data.charCodeAt(i);
  return bytes.buffer;
}

// FileLoader and ImageBitmapLoader both use fetch, even for data URIs.
// Keep GLB's native BIN chunk handling but never resolve a resource URL.
function localGLTF(parser) {
  const json = parser.json;
  const allocate = budget(maxExpanded);
  for (const view of json.bufferViews ?? []) allocate(view.byteLength);
  for (const accessor of json.accessors ?? []) {
    const components = {SCALAR:1, VEC2:2, VEC3:3, VEC4:4, MAT2:4, MAT3:9, MAT4:16};
    check(Number.isSafeInteger(accessor.count) && accessor.count <= maxIndices);
    allocate(accessor.count * components[accessor.type] * 4);
  }
  check((json.nodes?.length ?? 0) <= 20000 && (json.images?.length ?? 0) <= 64);
  const buffers = (json.buffers ?? []).map(({uri, byteLength}, index) => {
    check(Number.isSafeInteger(byteLength) && byteLength > 0 && byteLength <= maxExpanded);
    if (uri === undefined) {
      check(index === 0);
      return null;
    }
    const buffer = inline(uri, /^data:(?:application\/(?:octet-stream|gltf-buffer))?;base64,/i);
    check(buffer.byteLength === byteLength);
    return buffer;
  });
  parser.loadBuffer = async index => {
    check(Number.isInteger(index) && index >= 0 && index < buffers.length);
    // GLTFLoader installs the binary extension after registering plugins.
    const buffer = buffers[index] ?? parser.extensions.KHR_binary_glTF?.body;
    check(buffer?.byteLength >= json.buffers[index].byteLength);
    return buffer;
  };

  const imageData = /^data:image\/(png|jpeg|webp|avif);base64,/i;
  for (const image of json.images ?? []) {
    if (image.uri !== undefined) {
      if (typeof image.uri !== 'string' || !imageData.test(image.uri)) offline();
    } else {
      check(Number.isInteger(image.bufferView) && /^image\/(png|jpeg|webp|avif)$/i.test(image.mimeType));
    }
  }
  const pixels = budget(24 * MiB);
  const images = new Map();
  async function decode(image) {
    const data = image.uri ? inline(image.uri, imageData) :
      await parser.getDependency('bufferView', image.bufferView);
    check(data.byteLength <= 12 * MiB);
    const bitmap = await createImageBitmap(new Blob([data]), {colorSpaceConversion:'none', premultiplyAlpha:'none'});
    try {
      check(bitmap.width <= 4096 && bitmap.height <= 4096);
      pixels(bitmap.width * bitmap.height);
      return bitmap;
    } catch (error) {
      bitmap.close();
      throw error;
    }
  }
  parser.loadImageSource = async index => {
    if (!images.has(index)) images.set(index, decode(json.images[index]));
    const texture = new T.Texture(await images.get(index));
    texture.needsUpdate = true;
    return texture;
  };
  return {name:'UNUM_local_resources'};
}

// Count actual output rather than trusting FBX array headers.
async function checkDeflate(bytes, limit) {
  const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream('deflate'));
  const reader = stream.getReader();
  let size = 0;
  while (true) {
    const {value, done} = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > limit) {
      await reader.cancel();
      throw Error('Compressed model exceeds preview budget');
    }
  }
  check(size === limit);
}

// Walk binary FBX properties before FBXLoader inflates them into JS arrays.
async function checkFBX(bytes, view) {
  if (!decoder.decode(bytes.subarray(0, 18)).startsWith('Kaydara FBX Binary')) return;
  const width = view.getUint32(23, true) >= 7500 ? 8 : 4;
  const word = i => width === 8 ? Number(view.getBigUint64(i, true)) : view.getUint32(i, true);
  const reserve = budget(maxExpanded);
  const scalar = {C:1, D:8, F:4, I:4, L:8, Y:2};
  const array = {b:1, c:1, d:8, f:4, i:4, l:8};
  let offset = 27, properties = 0, compressed = 0;
  async function node(depth) {
    check(depth < 128);
    const end = word(offset), count = word(offset + width);
    offset += 3 * width;
    offset += 1 + view.getUint8(offset);
    if (!end) return;
    check(end <= bytes.length && (properties += count) <= 500000);
    for (let i = 0; i < count; i++) {
      const type = String.fromCharCode(view.getUint8(offset++));
      if (scalar[type]) offset += scalar[type];
      else if (type === 'S' || type === 'R') offset += 4 + view.getUint32(offset, true);
      else {
        const length = view.getUint32(offset, true);
        const encoding = view.getUint32(offset + 4, true);
        const stored = view.getUint32(offset + 8, true);
        const size = length * array[type];
        check(array[type] && encoding <= 1);
        reserve(length * 8);
        offset += 12;
        if (encoding) {
          check(++compressed <= 4096 && offset + stored <= end);
          await checkDeflate(bytes.subarray(offset, offset + stored), size);
        }
        offset += encoding ? stored : size;
      }
    }
    while (offset < end) await node(depth + 1);
    check(offset === end);
  }
  while (offset + 160 < bytes.length) {
    if (!word(offset)) break;
    await node(0);
  }
}

function surface(geometry, cloud = false) {
  const vertexColors = !!geometry.attributes.color;
  if (cloud) {
    return new T.Points(geometry, new T.PointsMaterial({vertexColors, size:2, sizeAttenuation:false}));
  }
  if (!geometry.attributes.normal) geometry.computeVertexNormals();
  return new T.Mesh(geometry, new T.MeshStandardMaterial({vertexColors, color: vertexColors ? 0xffffff : 0x869eb8, side:T.DoubleSide}));
}

// Only Blender scenes have already been expanded by the host.
export function withinModelLimit(length, ext) {
  return length > 0 && length <= (ext === 'blend' ? 256 : 32) * MiB;
}

// Indexed Blender meshes share positions. Allow more faces without increasing
// the vertex, index, or expanded-byte budgets. Count instances as separate draws.
export function sceneMeshCount(model, ext) {
  let meshes = 0, triangles = 0, indexedBlend = ext === 'blend';
  model.traverse(node => {
    if (node.isMesh) {
      indexedBlend &&= !!node.geometry.index;
      const count = node.geometry.index?.count ?? node.geometry.attributes.position.count;
      triangles += count / 3 * (node.isInstancedMesh ? node.count : 1);
    }
    if (node.isMesh || node.isPoints || node.isLine) meshes++;
  });
  check(meshes <= 4096 && triangles <= (indexedBlend ? 1_500_000 : 1_000_000));
  return meshes;
}

// Unsupported Blender shader graphs can collapse the entire scene to a
// white unlit silhouette. Show the surface like Blender's solid viewport
// only when no mesh has authored colour, lighting or texture to preserve.
export function shadeBlankScene(model) {
  const meshes = [];
  model.traverse(node => { if (node.isMesh) meshes.push(node); });
  const blank = m => m.isMeshBasicMaterial && !m.map && !m.alphaMap &&
    !m.vertexColors && !m.transparent && !m.wireframe && m.opacity === 1 &&
    m.color.r === 1 && m.color.g === 1 && m.color.b === 1;
  if (!meshes.every(node => [].concat(node.material).every(blank))) return;
  const solids = new Map();
  function solid({side}) {
    if (!solids.has(side)) solids.set(side, new T.MeshStandardMaterial({side, color:0xb6c2d0}));
    return solids.get(side);
  }
  for (const node of meshes) {
    const m = node.material;
    node.material = Array.isArray(m) ? m.map(solid) : solid(m);
  }
}

export async function loadModel(bytes, ext) {
  check(withinModelLimit(bytes.length, ext));
  const buffer = bytes.byteLength === bytes.buffer.byteLength ? bytes.buffer : bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
  const view = new DataView(buffer);
  const manager = new T.LoadingManager().setURLModifier(offline);
  let model;
  switch (ext) {
    case 'glb':
    case 'gltf':
      model = (await new GLTFLoader(manager).register(localGLTF).parseAsync(buffer, '')).scene;
      break;
    case 'obj':
      model = new OBJLoader(manager).parse(decoder.decode(bytes));
      model.traverse(node => {
        if (!node.isMesh) return;
        for (const m of [].concat(node.material)) {
          if (!m.vertexColors) m.color.setHex(0x869eb8);
        }
      });
      break;
    case 'ply': {
      const header = decoder.decode(bytes.subarray(0, 65536)).split('end_header');
      check(header.length > 1);
      const elements = budget(2 * maxVertices);
      for (const match of header[0].matchAll(/^\s*element\s+\S+\s+(\S+)/gm)) elements(Number(match[1]));
      const geometry = new PLYLoader(manager).parse(buffer);
      model = surface(geometry, !geometry.index?.count);
      break;
    }
    case 'stl': {
      const faces = view.getUint32(80, true);
      check(84 + faces * 50 === bytes.length || decoder.decode(bytes.subarray(0, 9)).includes('solid'));
      model = surface(new STLLoader(manager).parse(buffer));
      break;
    }
    case 'fbx': {
      await checkFBX(bytes, view);
      // FBX mixes file names and generated object URLs. Never dereference either.
      const textures = new T.TextureLoader(manager);
      textures.load = () => new T.Texture();
      manager.addHandler(/.*/, textures);
      model = new FBXLoader(manager).parse(buffer, '');
      break;
    }
    case 'blend': {
      // The host expands gzip/zstd with an output limit before entering the sandbox.
      check(bytes.length >= 12 && decoder.decode(bytes.subarray(0, 7)) === 'BLENDER');
      const loader = new BlendLoader(manager);
      loader.maxTextureSize = 1024;
      loader.downsizedMipmaps = false;
      loader.setTextureLoader(() => null);
      model = (await loader.parseAsync(buffer, '')).scene;
      break;
    }
    default: throw Error('Unsupported model format');
  }
  check(model?.isObject3D);
  const vertices = budget(maxVertices), indices = budget(maxIndices), nodes = budget(20000);
  let populated = false;
  model.traverse(node => {
    nodes(1);
    if (node.isLight) node.visible = false;
    if (!node.geometry) return;
    const count = node.geometry.attributes.position?.count ?? 0;
    const copies = node.isInstancedMesh ? node.count : 1;
    vertices(count * copies);
    indices((node.geometry.index?.count ?? count) * copies);
    populated ||= count * copies > 0;
  });
  check(populated);
  if (ext === 'blend') shadeBlankScene(model);
  return model;
}
