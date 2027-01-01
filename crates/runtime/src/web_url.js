;(() => {
  const update = globalThis.__webUrl, decode = globalThis.__webForm;
  delete globalThis.__webUrl;
  delete globalThis.__webForm;
  const parse = JSON.parse, encode = encodeURIComponent;
  const urls = new WeakMap(), params = new WeakMap();

  function required(count, min = 1) {
    if (count < min) throw new TypeError('Missing required argument');
  }
  // Web IDL USVString replaces isolated UTF-16 surrogates before crossing into Rust.
  function text(value) {
    return `${value}`.replace(/[\uD800-\uDFFF]/gu, '\uFFFD');
  }
  function component(value) {
    return encode(value).replace(/%20/g, '+').replace(/[!'()~]/g,
      c => '%' + c.charCodeAt(0).toString(16).toUpperCase());
  }
  function serialize(rows) {
    return rows.map(([key, value]) => component(key) + '=' + component(value)).join('&');
  }
  function state(map, obj) {
    const data = map.get(obj);
    if (!data) throw new TypeError('Illegal invocation');
    return data;
  }
  function sync(data) {
    if (data.owner) data.owner.parts = parse(update(data.owner.parts.href, 'search', serialize(data.rows)));
  }
  function iterator(obj, kind) {
    const data = state(params, obj);
    // Re-read rows at every step, including after replacement via URL.search or URL.href.
    return (function* () {
      for (let i = 0; i < data.rows.length; i++) {
        const [key, value] = data.rows[i];
        yield kind === 0 ? key : kind === 1 ? value : [key, value];
      }
    })();
  }
  class URLSearchParams {
    constructor(init = '') {
      let rows = [];
      if (init !== null && (typeof init === 'object' || typeof init === 'function')) {
        if (init[Symbol.iterator] != null) {
          for (const pair of init) {
            if (pair === null || (typeof pair !== 'object' && typeof pair !== 'function'))
              throw new TypeError('Expected a pair');
            const row = [...pair];
            if (row.length !== 2) throw new TypeError('Expected a pair');
            rows.push([text(row[0]), text(row[1])]);
          }
        } else {
          for (const key of Object.keys(init)) rows.push([text(key), text(init[key])]);
        }
      } else {
        rows = decode(text(init).replace(/^\?/, ''));
      }
      params.set(this, {rows});
    }
    get size() { return state(params, this).rows.length; }
    append(name, value) {
      required(arguments.length, 2);
      const data = state(params, this), row = [text(name), text(value)];
      data.rows.push(row);
      sync(data);
    }
    delete(name, value = undefined) {
      required(arguments.length);
      const data = state(params, this), key = text(name), val = value === undefined ? undefined : text(value);
      data.rows = data.rows.filter(([k, v]) => k !== key || (val !== undefined && v !== val));
      sync(data);
    }
    get(name) {
      required(arguments.length);
      const key = text(name);
      return state(params, this).rows.find(([k]) => k === key)?.[1] ?? null;
    }
    getAll(name) {
      required(arguments.length);
      const key = text(name);
      return state(params, this).rows.filter(([k]) => k === key).map(([, v]) => v);
    }
    has(name, value = undefined) {
      required(arguments.length);
      const key = text(name), val = value === undefined ? undefined : text(value);
      return state(params, this).rows.some(([k, v]) => k === key && (val === undefined || v === val));
    }
    set(name, value) {
      required(arguments.length, 2);
      const data = state(params, this), key = text(name), val = text(value);
      let found = false;
      data.rows = data.rows.filter(row => {
        if (row[0] !== key) return true;
        if (found) return false;
        found = true;
        row[1] = val;
        return true;
      });
      if (!found) data.rows.push([key, val]);
      sync(data);
    }
    sort() {
      const data = state(params, this);
      data.rows.sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0);
      sync(data);
    }
    entries() { return iterator(this, 2); }
    keys() { return iterator(this, 0); }
    values() { return iterator(this, 1); }
    forEach(callback, thisArg = undefined) {
      if (typeof callback !== 'function') throw new TypeError('Expected a callback');
      for (const [key, value] of iterator(this, 2)) Reflect.apply(callback, thisArg, [value, key, this]);
    }
    toString() { return serialize(state(params, this).rows); }
  }
  Object.defineProperty(URLSearchParams.prototype, Symbol.iterator,
    {value: URLSearchParams.prototype.entries, writable: true, configurable: true});

  function resolve(input, base) {
    const raw = update(text(input), 'parse', base === undefined ? null : text(base));
    return raw == null ? null : parse(raw);
  }
  function attach(obj, parts) {
    if (!parts) throw new TypeError('Invalid URL');
    urls.set(obj, {parts});
    return obj;
  }
  class URL {
    constructor(input, base = undefined) {
      required(arguments.length);
      attach(this, resolve(input, base));
    }
    static canParse(input, base = undefined) {
      required(arguments.length);
      return resolve(input, base) !== null;
    }
    static parse(input, base = undefined) {
      required(arguments.length);
      const parts = resolve(input, base);
      return parts && attach(Object.create(URL.prototype), parts);
    }
    get origin() { return state(urls, this).parts.origin; }
    get searchParams() {
      const data = state(urls, this);
      if (!data.query) {
        data.query = new URLSearchParams(data.parts.search);
        params.get(data.query).owner = data;
      }
      return data.query;
    }
    toString() { return state(urls, this).parts.href; }
    toJSON() { return state(urls, this).parts.href; }
  }
  for (const field of ['href', 'protocol', 'username', 'password', 'host', 'hostname', 'port',
                       'pathname', 'search', 'hash']) {
    Object.defineProperty(URL.prototype, field, {
      enumerable: true, configurable: true,
      get() { return state(urls, this).parts[field]; },
      set(value) {
        const data = state(urls, this), input = text(value);
        const parts = field === 'href' ? resolve(input) : parse(update(data.parts.href, field, input));
        if (!parts) throw new TypeError('Invalid URL');
        if (data.query && (field === 'search' || field === 'href'))
          params.get(data.query).rows = decode(parts.search.slice(1));
        data.parts = parts;
      },
    });
  }
  for (const type of [URL, URLSearchParams]) {
    const proto = type.prototype;
    for (const key of Object.getOwnPropertyNames(proto)) {
      if (key !== 'constructor') Object.defineProperty(proto, key, {enumerable: true});
    }
    Object.defineProperty(proto, Symbol.toStringTag, {value: type.name, configurable: true});
    Object.defineProperty(globalThis, type.name, {value: type, writable: true, configurable: true});
  }
})();
