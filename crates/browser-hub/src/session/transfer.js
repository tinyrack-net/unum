async function(op) {
  const current = () => this.isConnected && this.ownerDocument === document && top === window && location.href === op.url;
  if (!current()) return null;
  let size = 0;
  if (!op.download) {
    const valid = () => current() && this.matches('input[type=file]:not(:disabled)');
    if (!valid()) return null;
    const input = this;
    const parts = [];
    return {
      write(encoded) {
        const raw = atob(encoded);
        size += raw.length;
        if (size > op.max || raw.length > op.chunk || !valid()) return false;
        const part = new Uint8Array(raw.length);
        for (let i = 0; i < raw.length; i++) part[i] = raw.charCodeAt(i);
        parts.push(part);
        return true;
      },
      finish(file) {
        if (!valid() || size !== file.size || (input.form?.action ?? null) !== file.action) return false;
        const dt = new DataTransfer();
        dt.items.add(new File(parts, file.name, {type:file.mime}));
        parts.length = 0;
        input.files = dt.files;
        input.dispatchEvent(new Event('input', {bubbles:true}));
        if (valid()) input.dispatchEvent(new Event('change', {bubbles:true}));
        return true;
      }
    };
  }
  const link = this.closest('a[href]');
  if (!link || link.href !== op.href) return null;
  const url = new URL(op.href);
  if (url.origin !== location.origin || url.username || url.password || !/^https?:$/.test(url.protocol)) return null;
  url.hash = '';
  const res = await fetch(url, {credentials:'same-origin', mode:'same-origin', redirect:'error',
    referrerPolicy:'no-referrer', cache:'no-store', signal:AbortSignal.timeout(85000)});
  if (!res.body || res.status !== 200 || res.redirected || res.url !== url.href ||
      Number(res.headers.get('content-length')) > op.max) {
    await res.body?.cancel();
    return null;
  }
  const reader = res.body.getReader();
  let pending;
  return {
    async read() {
      let raw = '';
      while (raw.length < op.chunk) {
        if (!pending?.length) {
          const {done, value} = await reader.read();
          if (done) break;
          size += value.byteLength;
          if (size > op.max || !current() || link.href !== op.href) {
            await reader.cancel();
            return null;
          }
          pending = value;
        }
        const n = Math.min(pending.length, op.chunk - raw.length, 8192);
        raw += String.fromCharCode(...pending.subarray(0,n));
        pending = pending.subarray(n);
      }
      return raw ? btoa(raw) : false;
    }
  };
}
