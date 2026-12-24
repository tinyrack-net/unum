const [op] = args;
const inspect = () => {
  if (location.href !== op.url || !this.isConnected || this.ownerDocument !== document || top !== window ||
      this.matches('iframe,frame,object,embed,:disabled') || this.closest('[inert],[aria-disabled=true]')) return null;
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
  const sender = ['submit','image'].includes(control.type) ? control : submit;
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
    submitter:sender?.name, checked:control.checked};
  // Fail closed on oversized metadata.
  return JSON.stringify(info).length <= 16384 ? info : null;
};
const info = inspect();
if (!op.click) return info;
if (!info || typeof this.click !== 'function') return false;
this.scrollIntoView({block:'center',inline:'center'});
const b = this.getBoundingClientRect();
const hit = this.getRootNode().elementFromPoint(b.left+b.width/2, b.top+b.height/2);
if (!hit || !this.contains(hit) || !this.checkVisibility({opacityProperty:true,visibilityProperty:true})) return false;
const now = inspect();
if (!now || Object.keys(JSON.parse(JSON.stringify(now))).length !== Object.keys(op.click).length ||
    Object.keys(op.click).some(k => op.click[k] !== now[k])) return false;
this.click();
return true;
