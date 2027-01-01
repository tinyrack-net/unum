use serde_json::json;

fn check(code: &str) {
    let req = json!({"code": format!("{code}\nreturn true;")});
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), |_| panic!("host call"));
    assert_eq!(out.result, json!(true), "{:?}", out.error);
}

#[test]
fn immutable_parts_and_byte_slices() {
    check(
        r#"
        const data = new Uint8Array([0, 0xe2, 0x82, 0xac, 0]);
        const file = new File(['a', new DataView(data.buffer, 1, 2),
          new Blob([data.subarray(3, 4)]), 'b'], 'é', {type:'TEXT/PLAIN', lastModified:0});
        data.fill(1);
        if (!(file instanceof Blob) || file.size !== 5 || file.type !== 'text/plain' ||
            file.lastModified !== 0 || file.name !== 'é') throw Error('metadata');
        const slice = file.slice(-4, -1, 'bad\ntype');
        if (slice instanceof File || slice.type || await slice.text() !== '€') throw Error('slice');
        new Uint8Array(await file.arrayBuffer()).fill(0);
        const stream = file.stream();
        if (!(stream instanceof ReadableStream)) throw Error('stream');
        for await (const chunk of stream) chunk.fill(0);
        if (await file.text() !== 'a€b' || (await slice.bytes()).join() !== '226,130,172')
          throw Error('mutated');
        if (file.slice(4, 1).size || (await new Blob().bytes()).length) throw Error('empty');
        "#,
    );
}

#[test]
fn host_ranges_are_lazy_bounded_and_cancellable() {
    check(
        r#"
        const reads = [], size = 2 ** 33;
        const file = hostFile('big', size, '', async (offset, n) => {
          reads.push([offset, n]);
          return new Uint8Array(Math.min(n, 2)).fill(65);
        });
        const tail = new Blob(['!', file]).slice(-8).slice(3, 6);
        const reader = file.stream().getReader();
        await Promise.resolve();
        if (reads.length || !(file instanceof File)) throw Error('eager');
        if (await tail.text() !== 'AAA' || reads.length !== 2 || reads[0][0] !== size - 5 ||
            reads[0][1] !== 3 || reads[1][0] !== size - 3 || reads[1][1] !== 1) throw Error('range');
        await reader.read();
        await reader.cancel();
        if (reads.length !== 3 || reads[2][1] > 65536) throw Error('overread');
        for (const n of [0, 2]) {
          const bad = hostFile('bad', 1, '', async () => new Uint8Array(n));
          if (!await bad.bytes().then(() => false, e => e instanceof TypeError)) throw Error('EOF');
        }
        "#,
    );
}

#[test]
fn ordered_fields_and_file_conversion() {
    check(
        r#"
        const form = new FormData(), file = new File(['x'], 'a', {lastModified: 42});
        form.append('x', 1);
        form.append('y', file);
        form.append('x', 2);
        if (form.getAll('x').join() !== '1,2' || form.get('y') !== file) throw Error('append');
        form.set('x', file, 'b');
        form.append('z', new Blob());
        const renamed = form.get('x');
        if (renamed.name !== 'b' || renamed.lastModified !== 42 || file.name !== 'a' ||
            form.get('z').name !== 'blob' || [...form.keys()].join() !== 'x,y,z') throw Error('set');
        form.delete('y');
        if (form.has('y') || form.get('y') !== null) throw Error('delete');
        const seen = [];
        form.forEach((value, name, self) => { if (self === form) seen.push(name + value.name); });
        if (seen.join() !== 'xb,zblob') throw Error('iteration');
        "#,
    );
}

#[test]
fn multipart_snapshots_headers_and_streams_file_content() {
    check(
        r#"
        let reads = 0;
        const form = new FormData();
        form.append('a"\nb', '1\r2\n3');
        form.append('f', hostFile('x"\r', 2, '', async () => {
          reads++;
          return new Uint8Array([0, 255]);
        }));
        const {type, stream} = formBody(form);
        const boundary = type.split('boundary=')[1];
        form.delete('f');
        if (!boundary || !type.startsWith('multipart/form-data;') || reads) throw Error('body');
        const chunks = [];
        for await (const chunk of stream) {
          if (chunks.length === 0 && reads) throw Error('prefetch');
          chunks.push(chunk);
        }
        const expected = `--${boundary}\r\nContent-Disposition: form-data; name="a%22%0D%0Ab"\r\n\r\n` +
          `1\r\n2\r\n3\r\n--${boundary}\r\nContent-Disposition: form-data; name="f"; ` +
          `filename="x%22%0D"\r\nContent-Type: application/octet-stream\r\n\r\n`;
        const bytes = await new Blob(chunks).bytes();
        if (reads !== 1 || String.fromCharCode(...bytes) !== expected + `\x00\xff\r\n--${boundary}--\r\n`)
          throw Error('multipart bytes');
        "#,
    );
}
