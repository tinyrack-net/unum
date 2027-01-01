use serde_json::{Value, json};

fn check(code: &str, expected: Value) {
    let request = serde_json::from_value(json!({"code": code})).unwrap();
    let out = unum_runtime::run(request, |_| panic!("URL operations must not call the host"));
    assert_eq!(out.result, expected, "{:?}", out.error);
}

#[test]
fn resolves_and_updates_components() {
    check(
        r#"
        const u = new URL('../a b?x=1#frag', 'https://user:p@BÜCHER.example:443/foo/bar');
        const initial = [u.origin, u.host, u.port, u.pathname, u.search, u.hash, u.username, u.password];
        u.hostname = 'EXAMPLE.org'; u.port = '8080'; u.protocol = 'http';
        u.pathname = 'a?b'; u.username = 'a b'; u.password = '@'; u.hash = 'two words';
        u.port = '65536';
        return [initial, u.href, String(u), JSON.stringify(u) === JSON.stringify(u.href),
                new URL('mailto:test@example.org').origin, typeof __webUrl, typeof __webForm];
        "#,
        json!([
            [
                "https://xn--bcher-kva.example",
                "xn--bcher-kva.example",
                "",
                "/a%20b",
                "?x=1",
                "#frag",
                "user",
                "p"
            ],
            "http://a%20b:%40@example.org:8080/a%3Fb?x=1#two%20words",
            "http://a%20b:%40@example.org:8080/a%3Fb?x=1#two%20words",
            true,
            "null",
            "undefined",
            "undefined"
        ]),
    );
}

#[test]
fn keeps_live_query_and_iterator_across_replacements() {
    check(
        r#"
        const u = URL.parse('/?b=1&a=~%20&a=2#x', 'https://example.org');
        const p = u.searchParams, it = p.entries();
        p.sort();
        const sorted = u.search, first = it.next().value;
        u.search = 'one=1&two=2';
        const next = it.next().value;
        u.href = 'https://example.net/?x=1&y=3&x=2#h';
        p.set('x', 'a+b'); p.delete('y', '2'); p.append('x', '4');
        const updated = u.href;
        p.delete('x'); p.delete('y');
        return [sorted, first, next, updated, u.href, p === u.searchParams, p.size];
        "#,
        json!([
            "?a=%7E+&a=2&b=1",
            ["a", "~ "],
            ["two", "2"],
            "https://example.net/?x=a%2Bb&y=3&x=4#h",
            "https://example.net/#h",
            true,
            0
        ]),
    );
}

#[test]
fn form_encoding_and_iterables() {
    check(
        r#"
        const p = new URLSearchParams('?q=a+b&q=%2B&bad=%FF%zz&empty');
        const copy = new URLSearchParams(p);
        p.delete('q', '+');
        const seen = [];
        p.forEach(function(v,k,self) { this.push([k,v,self===p]); }, seen);
        return [copy.getAll('q'), p.has('q','+'), p.get('missing'), seen,
                String(new URLSearchParams({a: " !'()~*", b: '\ud800'})),
                [...new URLSearchParams(new Map([['x', 1]])).values()], [...p.keys()]];
        "#,
        json!([
            ["a b", "+"],
            false,
            null,
            [["q", "a b", true], ["bad", "�%zz", true], ["empty", "", true]],
            "a=+%21%27%28%29%7E*&b=%EF%BF%BD",
            ["1"],
            ["q", "bad", "empty"]
        ]),
    );
}

#[test]
fn invalid_inputs() {
    check(
        r#"
        const u = new URL('https://example.org');
        const fails = fn => { try { fn(); } catch (e) { return e instanceof TypeError; } return false; };
        return [URL.canParse('/'), URL.canParse('/', u), URL.parse('http://['),
                fails(() => new URL(u, 'bad')), fails(() => u.href = '/'), u.href,
                fails(() => new URLSearchParams([['x']])), fails(() => u.searchParams.append('x'))];
        "#,
        json!([false, true, null, true, true, "https://example.org/", true, true]),
    );
}
