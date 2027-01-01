use serde_json::{Value, json};
use std::{cell::RefCell, collections::VecDeque, rc::Rc};
use unum_proto::runtime::Frame;

const ADAPTER: &str = include_str!("../../core/src/runtime/pg_db.js");

// Run the real worker bootstrap and JSON bridge; only the database host is synthetic.
fn check(code: &str, exchanges: Vec<(Value, Value)>, expected: Value) {
    let req = json!({"live":true, "capsule":true, "pg_host":true, "code":format!("{ADAPTER}\n{code}")});
    let (requests, replies): (Vec<_>, VecDeque<_>) = exchanges.into_iter().unzip();
    let replies = RefCell::new(replies);
    let seen = Rc::new(RefCell::new(Vec::new()));
    let record = Rc::clone(&seen);
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), move |frame| {
        let Frame::Db(request) = frame else { panic!("unexpected non-DB frame") };
        record.borrow_mut().push(request);
        replies.borrow_mut().pop_front().map(|reply| reply.to_string())
    });
    assert_eq!(*seen.borrow(), requests, "{:?}", out.error);
    assert_eq!(out.error, None);
    assert_eq!(out.result, expected);
}

#[test]
fn repeated_queries_are_routed_to_the_parent_without_a_local_sql_budget() {
    check(
        r#"
        let last;
        for (let n = 1; n <= 33; n++) last = await db.one('SELECT $1 AS n', [n]);
        return last.n;
        "#,
        (1..=33)
            .map(|n| (json!({"op":"one","sql":"SELECT $1 AS n","params":[n]}), json!({"value":[{"n":n}]})))
            .collect(),
        json!(33),
    );
}

#[test]
fn lexical_alias_and_bound_statements() {
    check(
        r#"
        if (db !== DB || globalThis.db || globalThis.DB) throw Error('scope');
        const sql = 'SELECT $1 AS label';
        const stmt = DB.prepare(sql);
        return [await db.query(sql, ["a'b"]), await db.one('SELECT 1 WHERE false'),
            await db.execute('DELETE FROM t'), await stmt.bind('first').first(),
            await stmt.bind('all').all(), await DB.prepare('DELETE FROM t WHERE id=$1').bind(9).run()];
        "#,
        vec![
            (
                json!({"op":"query","sql":"SELECT $1 AS label","params":["a'b"]}),
                json!({"value":[{"label":"a'b"}]}),
            ),
            (json!({"op":"one","sql":"SELECT 1 WHERE false","params":[]}), json!({"value":[]})),
            (json!({"op":"execute","sql":"DELETE FROM t","params":[]}), json!({"value":2})),
            (
                json!({"op":"one","sql":"SELECT $1 AS label","params":["first"]}),
                json!({"value":[{"label":"first"},{"label":"ignored"}]}),
            ),
            (
                json!({"op":"query","sql":"SELECT $1 AS label","params":["all"]}),
                json!({"value":[{"label":"all"}]}),
            ),
            (json!({"op":"execute","sql":"DELETE FROM t WHERE id=$1","params":[9]}), json!({"value":1})),
        ],
        json!([[{"label":"a'b"}],null,2,{"label":"first"},{"results":[{"label":"all"}],"meta":{"changes":0}},{"results":[],"meta":{"changes":1}}]),
    );
}

#[test]
fn commit_rollback_and_callback_error() {
    check(
        r#"
        const count = await db.transaction(async tx => tx.execute('DELETE FROM t'));
        const cause = Error('cancel');
        try { await db.transaction(async () => { throw cause; }); }
        catch (e) { if (e !== cause) throw e; }
        try { await db.transaction(() => db.query('SELECT 1')); }
        catch (e) { return [count, e.message]; }
        "#,
        vec![
            (json!({"op":"begin"}), json!({"value":null})),
            (json!({"op":"execute","sql":"DELETE FROM t","params":[]}), json!({"value":4})),
            (json!({"op":"commit"}), json!({"value":null})),
            (json!({"op":"begin"}), json!({"value":null})),
            (json!({"op":"rollback"}), json!({"value":null})),
            (json!({"op":"begin"}), json!({"value":null})),
            (json!({"op":"query","sql":"SELECT 1","params":[]}), json!({"error":"statement failed"})),
            (json!({"op":"rollback"}), json!({"value":null})),
        ],
        json!([4, "statement failed"]),
    );
}

#[test]
fn cursor_closes_after_last_page_break_and_failure() {
    check(
        r#"
        const ids = [];
        const rows = () => db.iterate('SELECT $1 AS id', [7]);
        for await (const row of rows()) ids.push(row.id);
        for await (const row of rows()) { ids.push(row.id); break; }
        try { for await (const row of rows()) throw Error('unexpected row'); }
        catch (e) { return [ids, e.message]; }
        "#,
        vec![
            (json!({"op":"open","sql":"SELECT $1 AS id","params":[7]}), json!({"value":{"cursor":"a"}})),
            (json!({"op":"next","cursor":"a"}), json!({"value":{"rows":[{"id":1},{"id":2}],"done":false}})),
            (json!({"op":"next","cursor":"a"}), json!({"value":{"rows":[{"id":3}],"done":true}})),
            (json!({"op":"close","cursor":"a"}), json!({"value":null})),
            (json!({"op":"open","sql":"SELECT $1 AS id","params":[7]}), json!({"value":{"cursor":"b"}})),
            (json!({"op":"next","cursor":"b"}), json!({"value":{"rows":[{"id":4},{"id":5}],"done":false}})),
            (json!({"op":"close","cursor":"b"}), json!({"value":null})),
            (json!({"op":"open","sql":"SELECT $1 AS id","params":[7]}), json!({"value":{"cursor":"c"}})),
            (json!({"op":"next","cursor":"c"}), json!({"error":"cursor failed"})),
            (json!({"op":"close","cursor":"c"}), json!({"value":null})),
        ],
        json!([[1, 2, 3, 4], "cursor failed"]),
    );
}

#[test]
fn migration_passes_one_statement_intact() {
    check(
        r#"return await db.migrate(1, "CREATE TABLE t(label text DEFAULT ';')");"#,
        vec![(
            json!({"op":"migrate","version":1,"sql":"CREATE TABLE t(label text DEFAULT ';')"}),
            json!({"value":true}),
        )],
        json!(true),
    );
}
