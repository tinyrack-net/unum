const [op] = args;
const selecting = typeof op.select === 'string';
// Failures are fixed messages; page text never leaves this world through them.
const choose = () => {
  if (!(this instanceof HTMLSelectElement)) return {error:'not a native select; pass the ref of the <select> itself'};
  if (this.matches(':disabled')) return {error:'the select is disabled'};
  const normal = s => s.replace(/\s+/g, ' ').trim();
  const wanted = normal(op.select);
  const found = Array.from(this.options).filter(o =>
    (normal(o.label) === wanted || o.value === op.select) && getComputedStyle(o).display !== 'none');
  if (!found.length) return {error:'no option has this label or value; read the page again'};
  if (found.length > 1) return {error:'ambiguous option: several match this label or value; pass a value only one option has'};
  const [option] = found;
  if (option.matches(':disabled')) return {error:'the option is disabled'};
  return {option:option.label, optionValue:option.value, optionIndex:option.index, selectedIndex:this.selectedIndex};
};
const inspect = () => {
  if (location.href !== op.url || !this.isConnected || this.ownerDocument !== document || top !== window) return null;
  const choice = selecting ? choose() : {};
  if (choice.error) return choice;
  if (this.matches('iframe,frame,object,embed,:disabled') || this.closest('[inert],[aria-disabled=true]')) return null;
  const a = this.closest('a[href]');
  const control = this.closest('button,input,select,textarea') || this;
  const form = control.form;
  // Form controls named 'method', 'action', etc. shadow HTMLFormElement properties.
  // Read the native getters in the isolated world, not page-supplied named items.
  const formAttr = key => form ? Object.getOwnPropertyDescriptor(HTMLFormElement.prototype, key).get.call(form) : undefined;
  const elements = formAttr('elements');
  if (form && (!(elements instanceof HTMLFormControlsCollection) || elements.length > 512)) return null;
  const fields = form ? Array.from(elements) : [];
  const submit = fields.find(e => e.type === 'submit' || e.type === 'image');
  // A change handler submits the form itself, not through its first button.
  const sender = selecting ? undefined : ['submit','image'].includes(control.type) ? control : submit;
  const action = sender?.hasAttribute('formaction') ? sender.formAction : formAttr('action');
  const target = a?.target || sender?.formTarget || formAttr('target') || document.querySelector('base[target]')?.target || '';
  if (form && (typeof action !== 'string' || typeof target !== 'string')) return null;
  // Keep field contents in this isolated world, never in approvals, snapshots or CDP replies.
  // Object identity detects replacement even when labels and destinations are unchanged.
  const state = globalThis.__unumControls ??= {fields:new WeakMap(), next:0};
  let budget = 65536;
  const revisions = [];
  for (const e of fields) {
    if (typeof e.value !== 'string' && e.value !== undefined) return null;
    const value = e === this && op.edit ? '' : e.value;
    if ((budget -= (value?.length || 0) + (e.name?.length || 0)) < 0) return null;
    const key = JSON.stringify([e.name, e.type, e.disabled, e.checked, value, e.selectedIndex]);
    let previous = state.fields.get(e);
    if (!previous || previous.key !== key) {
      previous = {key, id:++state.next};
      state.fields.set(e,previous);
    }
    revisions.push(previous.id);
  }
  const href = a?.href;
  if (href && typeof href !== 'string') return null;
  const plain = (this.isContentEditable || this.matches('textarea') || (this.matches('input') &&
    ['text','tel','email','number','search','url'].includes(this.type))) && !this.matches('[data-unum-filled],[autocomplete~=one-time-code]');
  const label = this.getAttribute('aria-label') || (this.matches('button,a,[role=button]') ? this.innerText : '') || this.localName;
  const info = {revisions:revisions.join(','), label:label.slice(0,256), href, destination:href || action, target, plain,
    tag:this.localName, type:control.type, role:this.getAttribute('role'), name:control.name, id:this.id,
    method:sender?.getAttribute('formmethod') || formAttr('method'), form:form && Object.getOwnPropertyDescriptor(Element.prototype, 'id').get.call(form), action,
    download:a?.hasAttribute('download'), accept:this.accept, multiple:this.multiple,
    submitter:sender?.name, checked:control.checked, ...choice};
  // Fail closed on oversized metadata.
  return JSON.stringify(info).length <= 16384 ? info : null;
};
const info = inspect();
if (!op.click) return info;
if (!info || info.error || typeof this.click !== 'function') return false;
if (!op.blocker) this.scrollIntoView({block:'center',inline:'center'});
const b = this.getBoundingClientRect();
const hit = this.getRootNode().elementFromPoint(b.left+b.width/2, b.top+b.height/2);
if (!hit || !b.width || !b.height || !this.checkVisibility({opacityProperty:true,visibilityProperty:true})) return false;
if (!this.contains(hit)) return layers.blocked(this);
if (op.clear && layers.scan(op.binding)?.some(x=>x.blocking)!==false) return 'obscured';
if (op.blocker && !layers.valid(op.binding,op.blocker,this)) return false;
const now = inspect();
if (!now || Object.keys(JSON.parse(JSON.stringify(now))).length !== Object.keys(op.click).length ||
    Object.keys(op.click).some(k => op.click[k] !== now[k])) return false;
if (!selecting) this.click();
// Like a user's choice, picking the current option again changes nothing.
else if (this.selectedIndex !== now.optionIndex || this.selectedOptions.length !== 1) {
  this.selectedIndex = now.optionIndex;
  this.dispatchEvent(new Event('input', {bubbles:true, composed:true}));
  this.dispatchEvent(new Event('change', {bubbles:true}));
}
return true;
