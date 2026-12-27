import { DOMParser } from 'linkedom';

// Serialize a readable, shallow outline even for very deeply nested pages.
// Keep live refs separate from page attributes. Never parse or execute markup.
function attributes(el) {
  return Object.fromEntries(Array.from(el.attributes, a => [a.name, a.value]));
}
function elementJSON() {
  return {tag: this.localName, ref: this.ref, attributes: attributes(this), text: this.textContent};
}
function documentJSON() {
  const nodes = [], queue = [[this.documentElement, null]];
  while (queue.length) {
    const [node, parent] = queue.pop();
    if (!node) continue;
    if (node.nodeType === 3) {
      nodes.push({parent, text: node.data});
    } else if (node.nodeType === 1) {
      const index = nodes.length;
      const row = {parent, tag: node.localName, ref: node.ref};
      if (node.hasAttributes()) row.attributes = attributes(node);
      nodes.push(row);
      for (let child = node.lastChild; child; child = child.previousSibling) queue.push([child, index]);
    }
  }
  return {format: 'Detached DOM. parent is a row index; use ref for browser tools.', nodes};
}
function noClick() {
  throw Error(`Detached DOM: no click sent. Use browser_click with {ref:${this.ref}}. In runtime_run declare browser_click and use tools.call.`);
}
function noInput() {
  throw Error(`Detached DOM: no input sent. Use browser_type with {ref:${this.ref},text} for ordinary text, never secrets.`);
}
function noSelect() {
  throw Error(`Detached DOM: no option chosen. Use browser_select with {ref:${this.ref},value}.`);
}
function hideValue() { return ''; }

// No page markup is parsed. Text that resembles HTML stays a literal text node.
export function documentFromRows(rows) {
  const doc = new DOMParser().parseFromString('', 'text/html');
  Object.defineProperty(doc, 'toJSON', {value: documentJSON});
  const nodes = [];
  for (const [parent, tag, text, ref, attrs] of rows) {
    const node = tag === '#text' ? doc.createTextNode(text) : doc.createElement(tag);
    if (attrs) for (const [key, value] of Object.entries(attrs)) node.setAttribute(key, value);
    if (node.nodeType === 1) Object.defineProperty(node, 'toJSON', {value: elementJSON});
    if (ref != null) {
      Object.defineProperties(node, {ref: {value: ref}, click: {value: noClick}});
      if (tag === 'input' || tag === 'textarea' || tag === 'select') {
        Object.defineProperty(node, 'value', {get: hideValue, set: tag === 'select' ? noSelect : noInput});
      }
    }
    (parent === -1 ? doc : nodes[parent]).appendChild(node);
    nodes.push(node);
  }
  return doc;
}
