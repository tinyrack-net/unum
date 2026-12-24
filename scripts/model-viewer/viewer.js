import * as T from 'three';
import {OrbitControls} from 'three/addons/controls/OrbitControls.js';
import {RoomEnvironment} from 'three/addons/environments/RoomEnvironment.js';
import {loadModel} from './load.js';

function unavailable() {
  const status = document.querySelector('#status');
  status.style.display = 'grid';
  status.querySelector('span').hidden = true;
  status.lastElementChild.hidden = false;
  document.querySelector('canvas')?.remove();
}

function readBytes(encoded) {
  if (!encoded) {
    // Android transfers the scene once from the trusted parent after load.
    return new Promise(resolve => {
      function receive(event) {
        if (event.source !== parent || !(event.data instanceof ArrayBuffer)) return;
        window.removeEventListener('message', receive);
        resolve(new Uint8Array(event.data));
      }
      window.addEventListener('message', receive);
    });
  }
  const bytes = new Uint8Array(Math.floor(encoded.length / 4) * 3 -
    (encoded.endsWith('==') ? 2 : encoded.endsWith('=') ? 1 : 0));
  for (let i = 0, offset = 0; i < encoded.length; i += 65536) {
    const part = atob(encoded.slice(i, i + 65536));
    for (let j = 0; j < part.length; j++) bytes[offset++] = part.charCodeAt(j);
  }
  return bytes;
}

async function show() {
  const source = document.querySelector('#source');
  const encoded = source.textContent;
  const ext = source.dataset.format;
  source.remove();
  const bytes = await readBytes(encoded);
  const model = await loadModel(bytes, ext);
  const scene = new T.Scene();
  let meshes = 0, triangles = 0;
  model.traverse(n => {
    if (n.isMesh) {
      meshes++;
      const count = n.geometry.index?.count ?? n.geometry.attributes.position.count;
      triangles += count / 3 * (n.isInstancedMesh ? n.count : 1);
      if (!Number.isFinite(triangles) || triangles > 1000000 || meshes > 4096) throw Error('Scene limit');
    }
    if (n.isPoints || n.isLine) meshes++;
  });
  const bounds = new T.Box3().setFromObject(model, true);
  const radius = bounds.getBoundingSphere(new T.Sphere()).radius;
  if (!meshes || !Number.isFinite(radius) || radius <= 0) throw Error('Empty scene');
  const root = new T.Group();
  root.add(model);
  root.position.copy(bounds.getCenter(new T.Vector3())).negate();
  scene.add(root);
  const camera = new T.PerspectiveCamera(36, 1, radius / 100, radius * 100);
  const renderer = new T.WebGLRenderer({alpha:true, antialias:true});
  renderer.setPixelRatio(Math.min(2, devicePixelRatio));
  renderer.toneMapping = T.ACESFilmicToneMapping;
  const room = new RoomEnvironment();
  const pmrem = new T.PMREMGenerator(renderer);
  scene.environment = pmrem.fromScene(room, .04, .1, 100, {size: 64}).texture;
  room.dispose(); pmrem.dispose();
  scene.environmentIntensity = .75;
  const key = new T.DirectionalLight(0xfff5e8, 2.1);
  key.position.set(4, 6, 3);
  scene.add(key, new T.HemisphereLight(0xffffff, 0xa6bbdc, 1));
  const canvas = renderer.domElement;
  document.body.append(canvas);
  const orbit = new OrbitControls(camera,canvas);
  orbit.minDistance = radius*.3;
  orbit.maxDistance = radius*20;
  const draw = () => renderer.render(scene,camera);
  function reset() {
    orbit.target.set(0,0,0);
    camera.position.set(.55,.38,1).normalize().multiplyScalar(radius*3.85);
    orbit.update(); draw();
  }
  function resize(){
    camera.aspect = innerWidth / Math.max(innerHeight,1);
    // Fit the shorter dimension even inside a narrow split panel.
    camera.fov = T.MathUtils.radToDeg(2*Math.atan(Math.tan(Math.PI/10)/Math.min(1, Math.max(.05,camera.aspect))));
    camera.updateProjectionMatrix();
    renderer.setSize(innerWidth, innerHeight);
    draw();
  }
  reset(); resize();
  window.addEventListener('resize',resize);
  orbit.addEventListener('change',draw);
  canvas.addEventListener('dblclick',reset);
  canvas.addEventListener('webglcontextlost', unavailable, {once: true});
  document.querySelector('#status').style.display = 'none';
  canvas.dataset.meshes = meshes;
  canvas.dataset.triangles = renderer.info.render.triangles;
}
show().catch(unavailable);
