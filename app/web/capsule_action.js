// Fixed helper in a CDP isolated world in the Capsule iframe, not the host.
// No evaluation of selectors, input strings, or page-provided JavaScript.
function (action) {
  'use strict';
  const [kind] = ['click', 'fill', 'select', 'expectText'].filter(k => Object.hasOwn(action, k));
  const selector = action[kind];
  const value = action.value;
  if (!kind || typeof selector !== 'string' || !selector || selector.length > 512 ||
      (kind !== 'click' && (typeof value !== 'string' || value.length > 4096)))
    return {error:'invalid action'};
  let nodes;
  try { nodes = document.querySelectorAll(selector); }
  catch { return {error:'invalid CSS selector'}; }
  if (!nodes.length) return {wait:'no match'};
  if (nodes.length !== 1) return {error:'ambiguous selector'};
  const el = nodes[0];
  if (!(el instanceof HTMLElement) || !el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}) || el.closest('[inert]'))
    return {wait:'not visible'};
  if (kind === 'expectText') return el.innerText.includes(value) ? {ok:true} : {wait:'text not found'};
  if (el.matches(':disabled,[aria-disabled="true"]')) return {wait:'disabled'};
  if (el.closest('a,area,iframe,object,embed') ||
      (kind === 'click' && el.closest('label') && !el.matches('input,button')) ||
      el.matches('input[type=file],input[type=password],input[type=image]'))
    return {error:'unsupported control'};
  el.scrollIntoView({block:'center',inline:'nearest',behavior:'instant'});
  const rect = el.getBoundingClientRect();
  const hit = document.elementFromPoint(rect.left + rect.width/2, rect.top + rect.height/2);
  if (!hit || !el.contains(hit)) return {wait:'covered or outside viewport'};
  if (kind === 'click') {
    el.click();
    return {ok:true};
  }
  if (kind === 'select') {
    if (!(el instanceof HTMLSelectElement) || el.multiple) return {error:'expected a single select'};
    const option = [...el.options].find(o => o.value === value);
    if (!option || option.matches(':disabled')) return {wait:'option unavailable'};
  } else if (!(el instanceof HTMLTextAreaElement || (el instanceof HTMLInputElement &&
      ['text','search','email','number','date','time','datetime-local','month','week','tel','url'].includes(el.type))) || el.readOnly) {
    return {error:'expected editable text, date or number input'};
  }
  el.focus({preventScroll:true});
  el.value = value;
  if (el.value !== value || (kind === 'fill' && el.maxLength >= 0 && value.length > el.maxLength))
    return {error:'invalid input value'};
  for (const type of ['input','change']) el.dispatchEvent(new Event(type, {bubbles:true}));
  el.blur();
  return {ok:true};
}
