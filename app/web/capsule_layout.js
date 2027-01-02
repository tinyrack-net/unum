// CDP isolated world: read actual geometry without using Capsule JS prototypes.
(() => {
  const root = document.documentElement;
  const width = root.clientWidth, height = root.clientHeight;
  const scrollWidth = root.scrollWidth, scrollHeight = root.scrollHeight;
  const layout = [], overflow = [];
  const nodes = document.body.getElementsByTagName('*');
  for (let i = 0; i < Math.min(nodes.length, 2000); ++i) {
    const el = nodes[i], r = el.getBoundingClientRect();
    if (!r.width || !r.height) continue;
    const box = {tag:el.localName.slice(0, 40), id:el.id.slice(0, 64),
      x:Math.round(r.x), y:Math.round(r.y), width:Math.round(r.width), height:Math.round(r.height)};
    if (layout.length < 40) layout.push(box);
    if (overflow.length < 12 && (r.left < -1 || r.right > width + 1 || el.scrollWidth > el.clientWidth + 1))
      overflow.push(box);
  }
  return {width, height, scrollWidth, scrollHeight, layout, overflow,
    overflowX:scrollWidth > width, overflowY:scrollHeight > height,
    text:document.body.innerText.slice(0, 2000)};
})()
