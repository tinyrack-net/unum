use serde_json::json;

fn check(code: &str) {
    let req = json!({"code": format!("{code}\nreturn true;")});
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), |_| panic!("host call"));
    assert_eq!(out.result, json!(true), "{:?}", out.error);
}

#[test]
fn zero_watermark_pull_release_and_cancel() {
    check(
        r#"
        let pulls = 0, cancelled, busy = false;
        const stream = new ReadableStream({
          async pull(c) {
            if (busy) throw Error('overlapping pull');
            busy = true;
            await Promise.resolve();
            c.enqueue(++pulls);
            busy = false;
          },
          cancel(reason) { cancelled = reason; },
        }, {highWaterMark: 0});
        const r = stream.getReader();
        await Promise.resolve();
        if (!stream.locked || pulls) throw Error('prefetch');
        const rejects = p => p.then(() => false, e => e instanceof TypeError);
        if (!await rejects(stream.cancel())) throw Error('locked cancel');
        const pending = rejects(r.read()), closed = rejects(r.closed);
        r.releaseLock();
        if (!await pending || !await closed || !await rejects(r.read())) throw Error('release');
        const next = stream.getReader();
        const [a,b] = await Promise.all([next.read(), next.read()]);
        if (a.value !== 1 || b.value !== 2 || pulls !== 2) throw Error('read order');
        await next.cancel('stop');
        await next.closed;
        if (cancelled !== 'stop' || !(await next.read()).done) throw Error('cancel');
        "#,
    );
}

#[test]
fn iterator_tee_and_composite_cancellation() {
    check(
        r#"
        let reason, i = 0;
        const s = new ReadableStream({
          pull(c) { c.enqueue(++i); if (i === 4) c.close(); },
          cancel(r) { reason = r; },
        });
        for await (const x of s.values({preventCancel:true})) break;
        if (s.locked || reason !== undefined) throw Error('iterator release');
        const [a,b] = s.tee();
        const first = (async () => {
          for await (const x of a) { if (x !== 2) throw Error('first'); break; }
        })();
        let values = '';
        for await (const x of b) values += x;
        await first;
        if (values !== '234' || a.locked || b.locked) throw Error('tee');
        const [c,d] = new ReadableStream({cancel(r) { reason = r; }}).tee();
        await Promise.all([d.cancel(2),c.cancel(1)]);
        if (String(reason) !== '1,2') throw Error('cancel order');
        "#,
    );
}

#[test]
fn writable_pressure_and_ordered_close() {
    check(
        r#"
        let resume, log = '', ready = false;
        const s = new WritableStream({
          write(x) { log += x; if (x === 'ab') return new Promise(ok => resume = ok); },
          close() { log += '!'; },
        }, {highWaterMark:2, size:x => x.length});
        const w = s.getWriter();
        const a = w.write('ab'), b = w.write('c');
        w.ready.then(() => ready = true);
        await Promise.resolve();
        if (ready || log !== 'ab' || w.desiredSize !== -1) throw Error('pressure');
        resume();
        await w.ready;
        await Promise.all([a,b,w.close(),w.closed]);
        w.releaseLock();
        if (!ready || s.locked || log !== 'abc!') throw Error('close');
        "#,
    );
}

#[test]
fn transform_pipe_backpressure_and_flush() {
    check(
        r#"
        let n = 0, result = '';
        const source = new ReadableStream({
          pull(c) { c.enqueue(++n); if (n === 3) c.close(); },
        }, {highWaterMark:0});
        const t = new TransformStream({
          async transform(x,c) { await Promise.resolve(); c.enqueue(x*2); },
          flush(c) { c.enqueue('!'); },
        });
        const output = source.pipeThrough(t);
        for (let i = 0; i < 20; i++) await Promise.resolve();
        if (n !== 1) throw Error('read ahead ' + n);
        const sink = new WritableStream({write(x) { result += x; }});
        await output.pipeTo(sink, {preventClose:true});
        await sink.close();
        if (source.locked || output.locked || sink.locked || result !== '246!') throw Error(result);
        "#,
    );
}

#[test]
fn propagation_and_abort_while_read_pending() {
    check(
        r#"
        const failure = {}, rejected = p => p.then(() => false, e => e === failure);
        let cancelled, aborted;
        const source = () => new ReadableStream({
          pull(c) { c.enqueue(1); }, cancel(e) { cancelled = e; },
        });
        const sink = () => new WritableStream({abort(e) { aborted = e; }});
        const bad = new WritableStream({write() { throw failure; }});
        if (!await rejected(source().pipeTo(bad)) || cancelled !== failure) throw Error('sink');
        const broken = new ReadableStream({pull() { throw failure; }});
        if (!await rejected(broken.pipeTo(sink())) || aborted !== failure) throw Error('source');
        const t = new TransformStream({transform() { throw failure; }});
        const r = t.readable.getReader(), w = t.writable.getWriter();
        const errors = await Promise.all([r.read(),w.write(1),r.closed,w.closed].map(rejected));
        if (!errors.every(Boolean)) throw Error('transform');
        cancelled = aborted = undefined;
        const empty = new ReadableStream({cancel(e) { cancelled = e; }});
        const ctrl = new AbortController();
        const copy = empty.pipeTo(sink(), {signal:ctrl.signal, preventAbort:true});
        await Promise.resolve();
        ctrl.abort(failure);
        if (!await rejected(copy) || cancelled !== failure || aborted || empty.locked)
          throw Error('abort');
        "#,
    );
}
