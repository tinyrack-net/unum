  // Immutable ranges share storage. Only bytes crossing the public API are copied.
  const {hostFile, formBody} = (() => {
    const blobs = new WeakMap(), files = new WeakMap(), forms = new WeakMap();
    const chunkSize = 64 * 1024;
    const string = value => `${value}`.toWellFormed();
    const crlf = value => value.replace(/\r\n?|\n/g, '\r\n');
    function mime(value = '') {
      const type = string(value);
      return /[^\x20-\x7e]/.test(type) ? '' : type.toLowerCase();
    }
    function slot(map, key) {
      if (!map.has(key)) throw TypeError('Invalid receiver');
      return map.get(key);
    }
    function memory(bytes) {
      return {offset: 0, length: bytes.length, read: (i, n) => bytes.slice(i, i + n)};
    }
    function partBytes(part, native) {
      if (part instanceof ArrayBuffer) return new Uint8Array(part).slice();
      if (ArrayBuffer.isView(part))
        return new Uint8Array(part.buffer, part.byteOffset, part.byteLength).slice();
      const text = string(part);
      return new TextEncoder().encode(native ? text.replace(/\r\n?/g, '\n') : text);
    }
    function position(value, size) {
      const n = Math.trunc(+value) || 0;
      return n < 0 ? Math.max(size + n, 0) : Math.min(n, size);
    }
    // Both multipart and Blob streams advance only on demand. A host may
    // return a short read, but EOF before the declared length is an error.
    function rangeStream(ranges) {
      let current, used = 0, cancelled = false;
      return new ReadableStream({
        async pull(controller) {
          while (!current || used === current.length) {
            const next = ranges.next();
            if (next.done) return controller.close();
            current = next.value;
            used = 0;
          }
          const {offset, length, read} = current;
          const count = Math.min(chunkSize, length - used);
          const bytes = await read(offset + used, count);
          if (cancelled) return;
          if (!(bytes instanceof Uint8Array) || !bytes.length || bytes.length > count)
            throw TypeError('Invalid file read');
          used += bytes.length;
          controller.enqueue(bytes);
        },
        cancel() { cancelled = true; ranges.return?.(); },
      }, {highWaterMark: 0});
    }
    class Blob {
      constructor(parts = [], options = {}) {
        if (parts === null || typeof parts !== 'object' || !parts[Symbol.iterator])
          throw TypeError('Expected iterable Blob parts');
        const {type, endings = 'transparent'} = options ?? {};
        if (endings !== 'transparent' && endings !== 'native') throw TypeError('Invalid endings');
        const ranges = [];
        let size = 0;
        for (const part of parts) {
          if (blobs.has(part)) {
            const data = blobs.get(part);
            for (const range of data.ranges) ranges.push(range);
            size += data.size;
          } else {
            const bytes = partBytes(part, endings === 'native');
            if (bytes.length) ranges.push(memory(bytes));
            size += bytes.length;
          }
          if (!Number.isSafeInteger(size)) throw RangeError('Blob too large');
        }
        blobs.set(this, {ranges, size, type: mime(type)});
      }
      get size() { return slot(blobs, this).size; }
      get type() { return slot(blobs, this).type; }
      slice(start = 0, end = undefined, type = '') {
        const data = slot(blobs, this);
        const from = position(start, data.size);
        const to = end === undefined ? data.size : position(end, data.size);
        const ranges = [];
        let base = 0;
        for (const {offset, length, read} of data.ranges) {
          if (base >= to) break;
          const lo = Math.max(0, from - base), hi = Math.min(length, to - base);
          if (hi > lo) ranges.push({offset: offset + lo, length: hi - lo, read});
          base += length;
        }
        const blob = new Blob();
        blobs.set(blob, {ranges, size: Math.max(0, to - from), type: mime(type)});
        return blob;
      }
      stream() { return rangeStream(slot(blobs, this).ranges.values()); }
      async bytes() {
        const bytes = new Uint8Array(slot(blobs, this).size);
        let offset = 0;
        for await (const chunk of this.stream()) {
          bytes.set(chunk, offset);
          offset += chunk.length;
        }
        return bytes;
      }
      async arrayBuffer() { return (await this.bytes()).buffer; }
      async text() {
        const decoder = new TextDecoder(), parts = [];
        for await (const chunk of this.stream()) parts.push(decoder.decode(chunk, {stream: true}));
        parts.push(decoder.decode());
        return parts.join('');
      }
    }
    class File extends Blob {
      constructor(parts, name, options = {}) {
        if (arguments.length < 2 || parts === undefined) throw TypeError('Expected parts and name');
        super(parts, options);
        const {lastModified = Date.now()} = options ?? {};
        const time = Math.trunc(+lastModified);
        files.set(this, {name: string(name), lastModified: Number.isFinite(time) ? time : 0});
      }
      get name() { return slot(files, this).name; }
      get lastModified() { return slot(files, this).lastModified; }
      get webkitRelativePath() { return ''; }
    }
    function hostFile(name, size, type, read) {
      if (!Number.isSafeInteger(size) || size < 0 || typeof read !== 'function')
        throw TypeError('Invalid host file');
      const file = new File([], name, {type});
      blobs.set(file, {ranges: size ? [{offset: 0, length: size, read}] : [], size, type: file.type});
      return file;
    }
    function entry(name, value, filename) {
      if (arguments.length < 2) throw TypeError('Expected name and value');
      name = string(name);
      if (!blobs.has(value)) {
        if (arguments.length > 2) throw TypeError('Expected Blob');
        return [name, string(value)];
      }
      const file = files.get(value);
      if (file && filename === undefined) return [name, value];
      return [name, new File([value], filename === undefined ? 'blob' : filename,
        {type: blobs.get(value).type, lastModified: file?.lastModified})];
    }
    function field(args) {
      if (!args.length) throw TypeError('Expected field name');
      return string(args[0]);
    }
    class FormData {
      constructor(form = undefined) {
        if (form !== undefined) throw TypeError('HTML forms are unavailable');
        forms.set(this, []);
      }
      append(name, value) { slot(forms, this).push(entry(...arguments)); }
      set(name, value) {
        const pair = entry(...arguments), list = slot(forms, this);
        const first = list.findIndex(([key]) => key === pair[0]);
        if (first < 0) list.push(pair);
        else {
          list[first] = pair;
          forms.set(this, list.filter(([key], i) => i === first || key !== pair[0]));
        }
      }
      delete(name) {
        const key = field(arguments);
        forms.set(this, slot(forms, this).filter(([k]) => k !== key));
      }
      get(name) {
        const key = field(arguments);
        return slot(forms, this).find(([k]) => k === key)?.[1] ?? null;
      }
      getAll(name) {
        const key = field(arguments);
        return slot(forms, this).filter(([k]) => k === key).map(pair => pair[1]);
      }
      has(name) {
        const key = field(arguments);
        return slot(forms, this).some(([k]) => k === key);
      }
      *entries() {
        for (let i = 0; i < slot(forms, this).length; i++) yield [...forms.get(this)[i]];
      }
      *keys() { for (const [key] of this) yield key; }
      *values() { for (const [, value] of this) yield value; }
      forEach(callback, thisArg = undefined) {
        if (typeof callback !== 'function') throw TypeError('Expected callback');
        for (const [key, value] of this) callback.call(thisArg, value, key, this);
      }
    }
    Object.defineProperty(FormData.prototype, Symbol.iterator,
      {value: FormData.prototype.entries, writable: true, configurable: true});

    function quote(value) {
      return value.replace(/\r/g, '%0D').replace(/\n/g, '%0A').replace(/"/g, '%22');
    }
    function* multipart(entries, boundary) {
      const encoder = new TextEncoder();
      const text = s => memory(encoder.encode(s));
      for (const [name, value] of entries) {
        let header = `--${boundary}\r\nContent-Disposition: form-data; name="${quote(crlf(name))}"`;
        if (typeof value === 'string') {
          yield text(header + '\r\n\r\n');
          yield text(crlf(value));
        } else {
          const {type, ranges} = slot(blobs, value);
          header += `; filename="${quote(slot(files, value).name)}"\r\n`;
          yield text(header + `Content-Type: ${type || 'application/octet-stream'}\r\n\r\n`);
          yield* ranges;
        }
        yield text('\r\n');
      }
      yield text(`--${boundary}--\r\n`);
    }
    function formBody(form) {
      const entries = slot(forms, form).slice();
      let boundary = '----unum-';
      for (let i = 0; i < 4; i++)
        boundary += Math.floor(Math.random() * 0x100000000).toString(16).padStart(8, '0');
      return {type: `multipart/form-data; boundary=${boundary}`,
        stream: rangeStream(multipart(entries, boundary))};
    }
    for (const ctor of [Blob, File, FormData]) {
      Object.defineProperty(ctor.prototype, Symbol.toStringTag, {value: ctor.name, configurable: true});
      Object.defineProperty(globalThis, ctor.name, {value: ctor, writable: true, configurable: true});
    }
    return {hostFile, formBody};
  })();
