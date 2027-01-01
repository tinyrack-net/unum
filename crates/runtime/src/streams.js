  // Default (object-mode) Web Streams. Only Fetch needs the disturbance bit.
  const disturbedStreams = new WeakSet();
  function streamDisturbed(stream) { return disturbedStreams.has(stream); }
  function teeResponse(stream) { return splitResponse(stream); }
  const splitResponse = (() => {
    const sources = new WeakMap(), sinks = new WeakMap();
    const readers = new WeakMap(), writers = new WeakMap();
    const controllers = new WeakMap(), transforms = new WeakMap();
    const noop = () => {};
    const done = value => ({value, done: true});
    const chunk = value => ({value, done: false});
    const released = () => TypeError('Stream lock released');
    const locked = () => TypeError('Stream is locked');
    function slot(map, key) {
      const state = map.get(key);
      if (!state) throw TypeError('Invalid stream receiver');
      return state;
    }
    function deferred(internal = false) {
      let resolve, reject;
      const promise = new Promise((ok, fail) => { resolve = ok; reject = fail; });
      // ready/closed may reject before (or without) a user observing them.
      if (internal) promise.catch(noop);
      return {promise, resolve, reject};
    }
    function invalidate(owner, name, reason) {
      owner[name].reject(reason);
      owner[name] = deferred(true);
      owner[name].reject(reason);
    }
    function callbacks(target, ...names) {
      const result = {};
      for (const name of names) {
        const fn = target[name];
        if (fn === undefined) continue;
        if (typeof fn !== 'function') throw TypeError(`Invalid ${name} callback`);
        result[name] = fn.bind(target);
      }
      return result;
    }
    function strategy(options, fallback) {
      const {highWaterMark = fallback, size = () => 1} = options;
      const mark = +highWaterMark;
      if (!(mark >= 0)) throw RangeError('Invalid highWaterMark');
      if (typeof size !== 'function') throw TypeError('Invalid size callback');
      return {mark, size, total: 0, queue: []};
    }
    function measure({size}, value) {
      const n = +size(value);
      if (!Number.isFinite(n) || n < 0) throw RangeError('Invalid chunk size');
      return n;
    }
    function shift(s) {
      const item = s.queue.shift();
      s.total = s.queue.length ? Math.max(0, s.total - item.size) : 0;
      return item;
    }
    function controller(proto, state) {
      const c = Object.create(proto);
      controllers.set(c, state);
      return c;
    }
    async function invoke(fn, ...args) { return fn?.(...args); }

    // Readable: pulls never overlap. A request arriving during pull schedules
    // another check, but a pull returning without enqueue must not spin.
    function pull(s) {
      if (!s.started || s.status !== 'open' || s.closing ||
          (!s.requests.length && s.total >= s.mark)) return;
      if (s.pulling) { s.again = true; return; }
      s.pulling = true;
      invoke(s.ops.pull, s.controller).then(() => {
        s.pulling = false;
        if (s.again) { s.again = false; pull(s); }
      }, e => finishRead(s, 'error', e));
    }
    function finishRead(s, status, reason) {
      if (s.status !== 'open') return;
      s.status = status;
      s.reason = reason;
      s.queue.length = s.total = 0;
      s.ops = {};
      if (status === 'error') {
        s.owner?.closed.reject(reason);
        for (const p of s.requests) p.reject(reason);
      } else {
        s.owner?.closed.resolve();
        for (const p of s.requests) p.resolve(done());
      }
      s.requests.length = 0;
    }
    async function cancel(s, reason) {
      disturbedStreams.add(s.stream);
      if (s.status === 'error') throw s.reason;
      if (s.status === 'closed') return;
      const {cancel} = s.ops;
      finishRead(s, 'closed');
      await cancel?.(reason);
    }
    function checkOpen(s) {
      if (s.status !== 'open' || s.closing) throw TypeError('Stream is not open');
    }
    class ReadableStreamDefaultController {
      constructor() { throw TypeError('Illegal constructor'); }
      get desiredSize() {
        const s = slot(controllers, this);
        return s.status === 'error' ? null : s.status === 'closed' ? 0 : s.mark - s.total;
      }
      enqueue(value) {
        const s = slot(controllers, this);
        checkOpen(s);
        if (s.requests.length) s.requests.shift().resolve(chunk(value));
        else {
          try {
            const size = measure(s, value);
            checkOpen(s);
            s.queue.push({value, size});
            s.total += size;
          } catch (e) { finishRead(s, 'error', e); throw e; }
        }
        pull(s);
      }
      close() {
        const s = slot(controllers, this);
        checkOpen(s);
        s.closing = true;
        if (!s.queue.length) finishRead(s, 'closed');
      }
      error(reason) { finishRead(slot(controllers, this), 'error', reason); }
    }
    class ReadableStreamDefaultReader {
      constructor(stream) {
        const s = slot(sources, stream);
        if (s.owner) throw locked();
        const closed = deferred(true);
        if (s.status === 'closed') closed.resolve();
        if (s.status === 'error') closed.reject(s.reason);
        readers.set(this, s.owner = {s, closed});
      }
      get closed() { return slot(readers, this).closed.promise; }
      async read() {
        const {s} = slot(readers, this);
        if (!s) throw released();
        disturbedStreams.add(s.stream);
        if (s.status === 'closed') return done();
        if (s.status === 'error') throw s.reason;
        if (s.queue.length) {
          const {value} = shift(s);
          if (s.closing && !s.queue.length) finishRead(s, 'closed');
          else pull(s);
          return chunk(value);
        }
        const request = deferred();
        s.requests.push(request);
        pull(s);
        return request.promise;
      }
      async cancel(reason) {
        const {s} = slot(readers, this);
        if (!s) throw released();
        await cancel(s, reason);
      }
      releaseLock() {
        const owner = slot(readers, this), s = owner.s;
        if (!s) return;
        s.owner = owner.s = null;
        const e = released();
        invalidate(owner, 'closed', e);
        for (const request of s.requests) request.reject(e);
        s.requests.length = 0;
      }
    }
    class ReadableStream {
      constructor(source = {}, options = {}) {
        if (source.type !== undefined) throw RangeError('Only default streams are supported');
        const s = {...strategy(options, 1), stream: this, status: 'open', requests: [],
          ops: callbacks(source, 'start', 'pull', 'cancel')};
        sources.set(this, s);
        s.controller = controller(ReadableStreamDefaultController.prototype, s);
        Promise.resolve(s.ops.start?.(s.controller)).then(() => {
          s.started = true;
          pull(s);
        }, e => finishRead(s, 'error', e));
      }
      get locked() { return !!slot(sources, this).owner; }
      getReader({mode} = {}) {
        if (mode !== undefined) throw TypeError('Only default readers are supported');
        return new ReadableStreamDefaultReader(this);
      }
      async cancel(reason) {
        const s = slot(sources, this);
        if (s.owner) throw locked();
        await cancel(s, reason);
      }
      values({preventCancel = false} = {}) {
        const reader = this.getReader();
        let ended = false, tail = Promise.resolve();
        function step(operation) {
          const result = tail.then(operation);
          tail = result.then(noop, noop);
          return result;
        }
        function end() { ended = true; reader.releaseLock(); }
        return {
          [Symbol.asyncIterator]() { return this; },
          next: () => step(async () => {
            if (ended) return done();
            try {
              const result = await reader.read();
              if (result.done) end();
              return result;
            } catch (e) { end(); throw e; }
          }),
          return: value => step(async () => {
            if (!ended) {
              const pending = preventCancel ? undefined : reader.cancel(value);
              end();
              await pending;
            }
            return done(value);
          }),
        };
      }
      tee() { return tee(this.getReader()); }
      async pipeTo(destination, options) { await pipe(this, destination, options); }
      pipeThrough({readable, writable}, options) {
        slot(sources, readable);
        pipe(this, writable, options).catch(noop);
        return readable;
      }
    }
    Object.defineProperty(ReadableStream.prototype, Symbol.asyncIterator, {
      value: ReadableStream.prototype.values, writable: true, configurable: true,
    });

    function tee(reader, copyBytes = false) {
      const branches = [], reasons = [], cancelled = [false, false];
      const completion = deferred(true);
      let reading, finished = false;
      function finish(failed, reason) {
        if (finished) return;
        finished = true;
        for (const [i, c] of branches.entries()) {
          if (!cancelled[i]) failed ? c.error(reason) : c.close();
        }
        completion.resolve();
      }
      reader.closed.catch(e => finish(true, e));
      return [0, 1].map(i => new ReadableStream({
        start(c) { branches[i] = c; },
        pull() {
          if (!reading) reading = reader.read().then(({value, done}) => {
            reading = null;
            if (finished) return;
            if (done) return finish(false);
            try {
              const second = copyBytes && !cancelled[1] && value instanceof Uint8Array
                ? value.slice() : value;
              if (!cancelled[0]) branches[0].enqueue(value);
              if (!cancelled[1]) branches[1].enqueue(second);
            } catch (e) { finish(true, e); reader.cancel(e).catch(noop); }
          }, e => finish(true, e));
          return reading;
        },
        cancel(reason) {
          cancelled[i] = true;
          reasons[i] = reason;
          if (cancelled[1 - i] && !finished) {
            finished = true;
            completion.resolve(reader.cancel(reasons));
          }
          return completion.promise;
        },
      }));
    }

    // Writable: keep the in-flight write in the size accounting until settled.
    function pressure(s) {
      const blocked = !s.closing && s.total >= s.mark;
      if (s.owner && blocked !== s.blocked) {
        if (blocked) s.owner.ready = deferred(true);
        else s.owner.ready.resolve();
      }
      s.blocked = blocked;
    }
    function failWrite(s, reason) {
      if (s.status !== 'open') return;
      s.status = 'erroring';
      s.reason = reason;
      if (s.owner) {
        if (s.blocked) s.owner.ready.reject(reason);
        else invalidate(s.owner, 'ready', reason);
      }
      pump(s);
    }
    async function pump(s) {
      if (s.busy || !s.started) return;
      s.busy = true;
      while (s.status === 'open' && s.queue.length) {
        const item = s.queue[0];
        try {
          await s.ops.write?.(item.value, s.controller);
          item.resolve();
        } catch (e) { item.reject(e); failWrite(s, e); }
        shift(s);
        if (s.status === 'open') pressure(s);
      }
      if (s.status === 'open' && s.closing) {
        try {
          await s.ops.close?.();
          s.status = 'closed';
          s.ops = {};
          s.closing.resolve();
          s.aborting?.resolve();
          s.owner?.closed.resolve();
        } catch (e) {
          s.closing.reject(e);
          s.aborting?.reject(e);
          s.aborting = null;
          failWrite(s, e);
        }
      }
      if (s.status === 'erroring') {
        s.status = 'error';
        for (const item of s.queue) item.reject(s.reason);
        s.queue.length = s.total = 0;
        if (s.aborting) {
          try { await s.ops.abort?.(s.reason); s.aborting.resolve(); }
          catch (e) { s.aborting.reject(e); }
        }
        s.ops = {};
        s.closing?.reject(s.reason);
        s.owner?.closed.reject(s.reason);
      }
      s.busy = false;
    }
    async function close(s) {
      if (!s) throw released();
      if (s.status === 'error' || s.status === 'erroring') throw s.reason;
      checkOpen(s);
      s.closing = deferred();
      pressure(s);
      pump(s);
      return s.closing.promise;
    }
    async function abort(s, reason) {
      if (!s) throw released();
      if (s.status === 'closed' || s.status === 'error') return;
      if (s.aborting) return s.aborting.promise;
      if (s.status === 'erroring') throw s.reason;
      const pending = s.aborting = deferred();
      s.abortController?.abort(reason);
      failWrite(s, reason);
      return pending.promise;
    }
    class WritableStreamDefaultController {
      constructor() { throw TypeError('Illegal constructor'); }
      get signal() { return slot(controllers, this).abortController?.signal; }
      error(reason) { failWrite(slot(controllers, this), reason); }
    }
    class WritableStreamDefaultWriter {
      constructor(stream) {
        const s = slot(sinks, stream);
        if (s.owner) throw locked();
        const ready = deferred(true), closed = deferred(true);
        if (s.status === 'error' || s.status === 'erroring') ready.reject(s.reason);
        else if (!s.blocked) ready.resolve();
        if (s.status === 'closed') closed.resolve();
        if (s.status === 'error') closed.reject(s.reason);
        writers.set(this, s.owner = {s, closed, ready});
      }
      get closed() { return slot(writers, this).closed.promise; }
      get ready() { return slot(writers, this).ready.promise; }
      get desiredSize() {
        const {s} = slot(writers, this);
        if (!s) throw released();
        return s.status === 'open' ? s.mark - s.total : s.status === 'closed' ? 0 : null;
      }
      async write(value) {
        const owner = slot(writers, this), s = owner.s;
        if (!s) throw released();
        if (s.status === 'error' || s.status === 'erroring') throw s.reason;
        checkOpen(s);
        let size;
        try { size = measure(s, value); }
        catch (e) { failWrite(s, e); throw e; }
        if (s.owner !== owner) throw released();
        checkOpen(s);
        const item = {...deferred(), value, size};
        s.queue.push(item);
        s.total += size;
        pressure(s);
        pump(s);
        return item.promise;
      }
      close() { return close(slot(writers, this).s); }
      abort(reason) { return abort(slot(writers, this).s, reason); }
      releaseLock() {
        const owner = slot(writers, this);
        if (!owner.s) return;
        owner.s.owner = owner.s = null;
        const e = released();
        invalidate(owner, 'ready', e);
        invalidate(owner, 'closed', e);
      }
    }
    class WritableStream {
      constructor(sink = {}, options = {}) {
        if (sink.type !== undefined) throw RangeError('Only default sinks are supported');
        const s = {...strategy(options, 1), status: 'open',
          ops: callbacks(sink, 'start', 'write', 'abort', 'close')};
        sinks.set(this, s);
        pressure(s);
        s.controller = controller(WritableStreamDefaultController.prototype, s);
        s.abortController = new globalThis.AbortController();
        Promise.resolve(s.ops.start?.(s.controller)).then(() => {
          s.started = true;
          pump(s);
        }, e => { failWrite(s, e); s.started = true; pump(s); });
      }
      get locked() { return !!slot(sinks, this).owner; }
      getWriter() { return new WritableStreamDefaultWriter(this); }
      async close() {
        if (this.locked) throw locked();
        await close(slot(sinks, this));
      }
      async abort(reason) {
        if (this.locked) throw locked();
        await abort(slot(sinks, this), reason);
      }
    }

    // Observe both ends even while blocked on ready or an empty source.
    function pipe(source, destination, {
      preventClose, preventAbort, preventCancel, signal,
    } = {}) {
      const input = slot(sources, source), output = slot(sinks, destination);
      if (input.owner || output.owner) throw locked();
      if (signal !== undefined && !(signal instanceof globalThis.AbortSignal))
        throw TypeError('Invalid AbortSignal');
      const reader = new ReadableStreamDefaultReader(source);
      const writer = new WritableStreamDefaultWriter(destination);
      disturbedStreams.add(source);
      const result = deferred();
      let stopping = false, reading = false, writing;
      const onAbort = () => stop('signal', signal.reason);
      async function stop(origin, reason) {
        if (stopping) return;
        stopping = true;
        try {
          signal?.removeEventListener('abort', onAbort);
          if (origin === 'end') {
            if (writing) await writing;
            if (!preventClose) await writer.close();
            result.resolve();
          } else {
            const actions = [];
            if (origin !== 'sink' && !preventAbort) actions.push(writer.abort(reason));
            if (origin !== 'source' && !preventCancel) actions.push(reader.cancel(reason));
            await Promise.all(actions);
            result.reject(reason);
          }
        } catch (e) { result.reject(e); }
        finally { reader.releaseLock(); writer.releaseLock(); }
      }
      async function copy() {
        while (!stopping) {
          try { await writer.ready; } catch (e) { return stop('sink', e); }
          if (stopping) return;
          let item;
          reading = true;
          try { item = await reader.read(); } catch (e) { return stop('source', e); }
          reading = false;
          if (stopping) return;
          if (item.done) return stop('end');
          writing = writer.write(item.value);
          writing.catch(e => stop('sink', e));
          if (input.status === 'closed') return stop('end');
        }
      }
      if (signal?.aborted) onAbort();
      else {
        signal?.addEventListener('abort', onAbort);
        reader.closed.then(() => { if (!reading) stop('end'); }, e => stop('source', e));
        writer.closed.then(() => stop('sink', TypeError('Destination closed')), e => stop('sink', e));
        if (output.closing) stop('sink', TypeError('Destination closing'));
        else copy();
      }
      return result.promise;
    }

    // The readable side defaults to HWM 0. Its pull opens the gate for
    // transforms until an enqueue satisfies demand (including pending reads).
    function failTransform(t, reason) {
      if (t.failed) return;
      t.failed = true;
      t.reason = reason;
      t.input.error(reason);
      t.output.error(reason);
      t.gate?.resolve();
    }
    class TransformStreamDefaultController {
      constructor() { throw TypeError('Illegal constructor'); }
      get desiredSize() { return slot(controllers, this).output.desiredSize; }
      enqueue(value) {
        const t = slot(controllers, this);
        try { t.output.enqueue(value); }
        catch (e) { failTransform(t, e); throw e; }
        if (t.output.desiredSize <= 0 && !controllers.get(t.output).requests.length)
          t.gate ??= deferred();
      }
      error(reason) { failTransform(slot(controllers, this), reason); }
      terminate() {
        const t = slot(controllers, this);
        if (!t.failed) {
          t.output.close();
          t.failed = true;
          t.reason = TypeError('Transform terminated');
          t.input.error(t.reason);
          t.gate?.resolve();
        }
      }
    }
    class TransformStream {
      constructor(transformer = {}, writableStrategy, readableStrategy = {}) {
        if (transformer.readableType !== undefined || transformer.writableType !== undefined)
          throw RangeError('Only default transforms are supported');
        const ops = callbacks(transformer, 'start', 'transform', 'flush', 'cancel');
        const t = {gate: deferred()};
        const c = controller(TransformStreamDefaultController.prototype, t);
        const started = deferred(true);
        async function cancel(reason) {
          failTransform(t, reason);
          if (!t.finished) {
            t.finished = true;
            await ops.cancel?.(reason);
          }
        }
        const readable = new ReadableStream({
          start(output) { t.output = output; return started.promise; },
          pull() { t.gate?.resolve(); t.gate = null; },
          cancel,
        }, {highWaterMark: readableStrategy.highWaterMark ?? 0, size: readableStrategy.size});
        const writable = new WritableStream({
          start(input) {
            t.input = input;
            input.signal.addEventListener('abort', () => t.gate?.resolve());
            return started.promise;
          },
          async write(value) {
            if (t.gate) await t.gate.promise;
            if (t.failed) throw t.reason;
            if (t.input.signal.aborted) return;
            try {
              if (ops.transform) await ops.transform(value, c);
              else c.enqueue(value);
            } catch (e) { failTransform(t, e); throw e; }
          },
          async close() {
            t.finished = true;
            try {
              await ops.flush?.(c);
              if (t.failed) throw t.reason;
              t.output.close();
            } catch (e) { failTransform(t, e); throw e; }
          },
          abort: cancel,
        }, writableStrategy);
        transforms.set(this, {readable, writable});
        started.resolve(ops.start?.(c));
      }
      get readable() { return slot(transforms, this).readable; }
      get writable() { return slot(transforms, this).writable; }
    }

    for (const ctor of [ReadableStream, ReadableStreamDefaultReader, ReadableStreamDefaultController,
      WritableStream, WritableStreamDefaultWriter, WritableStreamDefaultController,
      TransformStream, TransformStreamDefaultController]) {
      Object.defineProperty(ctor.prototype, Symbol.toStringTag, {value: ctor.name, configurable: true});
      Object.defineProperty(globalThis, ctor.name, {value: ctor, writable: true, configurable: true});
    }
    return stream => tee(new ReadableStreamDefaultReader(stream), true);
  })();
