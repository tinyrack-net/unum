//! Positive SQL subset for capsule stores. This complements, never replaces,
//! a restricted DB role and a search_path containing only trusted namespaces.
use anyhow::{Result, ensure};
use sqlparser::{
    ast::{helpers::stmt_create_table::CreateTableBuilder, *},
    dialect::PostgreSqlDialect,
    parser::Parser,
    tokenizer::{Token, Tokenizer},
};
use std::ops::ControlFlow;

#[derive(Debug)]
pub(super) struct Complexity {
    pub actual: u64,
    pub max: u64,
    pub unit: &'static str,
}
impl std::fmt::Display for Complexity {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("SQL parser complexity limit")
    }
}
impl std::error::Error for Complexity {}
const DENIED: &str = "unsupported capsule SQL";

pub(super) fn validate(sql: &str, op: &str) -> Result<String> {
    ensure!(sql.len() <= super::STATEMENT_BYTES && !sql.contains('\0'), DENIED);
    let dialect = PostgreSqlDialect {};
    let mut tokens = Tokenizer::new(&dialect, sql).tokenize().map_err(|_| anyhow::anyhow!(DENIED))?;
    tokens.retain(|t| !matches!(t, Token::Whitespace(_)));
    if matches!(tokens.last(), Some(Token::SemiColon)) {
        tokens.pop();
    }
    // Bound both parser recursion and left-deep ASTs before parsing. Rebuild
    // from individual tokens: no comments, fused operators or raw SQL tails.
    ensure!(!tokens.is_empty(), DENIED);
    ensure!(
        tokens.len() <= super::MAX_TOKENS,
        Complexity { actual: tokens.len() as u64, max: super::MAX_TOKENS as u64, unit: "tokens" }
    );
    let Some(Token::Word(first)) = tokens.first() else { anyhow::bail!(DENIED) };
    let verb = first.value.to_ascii_lowercase();
    ensure!(
        matches!(
            (op, verb.as_str()),
            ("query" | "one" | "open", "select" | "with")
                | ("execute", "insert" | "update" | "delete" | "with")
                | ("migrate", "create")
        ),
        DENIED
    );
    let mut normalized = String::new();
    let mut depth = 0i32;
    for token in &tokens {
        use Token::*;
        if !normalized.is_empty() {
            normalized.push(' ');
        }
        match token {
            Word(w) => ensure!(identifier(&w.value) && matches!(w.quote_style, None | Some('"')), DENIED),
            Number(n, false) => {
                ensure!(n.bytes().all(|b| b.is_ascii_digit() || b".eE+-".contains(&b)), DENIED)
            }
            Placeholder(s) => ensure!(
                s.strip_prefix('$').is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit())),
                DENIED
            ),
            SingleQuotedString(s) => {
                ensure!(!s.contains('\\'), DENIED);
                normalized.push('\'');
                normalized.push_str(&s.replace('\'', "''"));
                normalized.push('\'');
                continue;
            }
            LParen => depth += 1,
            RParen => depth -= 1,
            Comma | Period | Eq | Neq | Lt | Gt | LtEq | GtEq | Plus | Minus | Mul | Div | Mod
            | StringConcat | DoubleColon | Arrow | LongArrow | HashArrow | HashLongArrow | AtArrow
            | ArrowAt | HashMinus | Question | QuestionAnd | QuestionPipe => (),
            _ => anyhow::bail!(DENIED),
        }
        ensure!(depth >= 0, DENIED);
        ensure!(
            depth <= super::MAX_DEPTH,
            Complexity { actual: depth as u64, max: super::MAX_DEPTH as u64, unit: "levels" }
        );
        normalized.push_str(&token.to_string());
    }
    ensure!(depth == 0, DENIED);
    let mut parser = Parser::new(&dialect).with_recursion_limit(super::PARSER_DEPTH).with_tokens(tokens);
    let stmt = parser.parse_statement().map_err(|_| anyhow::anyhow!(DENIED))?;
    ensure!(parser.peek_token().token == Token::EOF, DENIED);
    let allowed = match (&stmt, op) {
        (Statement::Query(q), "query" | "one" | "open") => select_body(&q.body),
        (Statement::Query(q), "execute") => {
            matches!(&*q.body, SetExpr::Insert(_) | SetExpr::Update(_) | SetExpr::Delete(_))
        }
        (Statement::Insert(_) | Statement::Update(_) | Statement::Delete(_), "execute") => true,
        (Statement::CreateTable(t), "migrate") => table(t),
        (Statement::CreateIndex(i), "migrate") => index(i),
        _ => false,
    };
    ensure!(allowed && stmt.visit(&mut Policy { root: &stmt }).is_continue(), DENIED);
    Ok(normalized)
}

pub(super) fn identifier(s: &str) -> bool {
    let name = s.to_ascii_lowercase();
    s.len() <= 63
        && s.starts_with(|c: char| c.is_ascii_alphabetic())
        && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
        && !["pg_", "sql_", "unum_"].iter().any(|prefix| name.starts_with(prefix))
        && !matches!(
            name.as_str(),
            "information_schema"
                | "current_user"
                | "session_user"
                | "user"
                | "current_role"
                | "current_catalog"
                | "current_schema"
                | "system_user"
                | "tableoid"
                | "xmin"
                | "xmax"
                | "cmin"
                | "cmax"
                | "ctid"
        )
}

fn local(n: &ObjectName) -> bool {
    matches!(&n.0[..], [ObjectNamePart::Identifier(id)] if identifier(&id.value))
}

fn scalar(ty: &DataType) -> bool {
    use DataType::*;
    matches!(
        ty,
        Text | Varchar(_)
            | Bool
            | Boolean
            | SmallInt(None)
            | Integer(None)
            | Int(None)
            | BigInt(None)
            | Int2(None)
            | Int4(None)
            | Int8(None)
            | Numeric(_)
            | Decimal(_)
            | Real
            | DoublePrecision
            | JSON
            | JSONB
            | Date
            | Timestamp(..)
            | Time(..)
            | Uuid
            | Bytea
    )
}

fn key(columns: &[IndexColumn]) -> bool {
    columns.iter().all(|c| c.operator_class.is_none() && matches!(c.column.expr, Expr::Identifier(_)))
}

fn column(c: &ColumnDef) -> bool {
    let serial = matches!(&c.data_type, DataType::Custom(n,args) if local(n)
        && args.is_empty() && matches!(n.to_string().to_ascii_lowercase().as_str(), "serial" | "bigserial"));
    if !scalar(&c.data_type) && !serial {
        return false;
    }
    c.options.iter().all(|o| match &o.option {
        ColumnOption::Null | ColumnOption::NotNull | ColumnOption::Default(_) | ColumnOption::Check(_) => {
            true
        }
        ColumnOption::Generated {
            generated_as: GeneratedAs::Always | GeneratedAs::ByDefault,
            sequence_options: Some(opts),
            generation_expr: None,
            ..
        } => opts.is_empty(),
        ColumnOption::PrimaryKey(k) => {
            k.index_options.is_empty() && k.index_type.is_none() && key(&k.columns)
        }
        ColumnOption::Unique(k) => k.index_options.is_empty() && k.index_type.is_none() && key(&k.columns),
        ColumnOption::ForeignKey(k) => local(&k.foreign_table),
        _ => false,
    })
}

fn table(t: &CreateTable) -> bool {
    // Reject all other options, including LIKE, INHERITS, AS, partitioning,
    // temporary tables and storage options, even as the parser grows.
    local(&t.name)
        && !t.columns.is_empty()
        && t == &CreateTableBuilder::new(t.name.clone())
            .if_not_exists(t.if_not_exists)
            .columns(t.columns.clone())
            .constraints(t.constraints.clone())
            .build()
        && t.columns.iter().all(column)
        && t.constraints.iter().all(|constraint| match constraint {
            TableConstraint::PrimaryKey(k) => {
                k.index_options.is_empty() && k.index_type.is_none() && key(&k.columns)
            }
            TableConstraint::Unique(k) => {
                k.index_options.is_empty() && k.index_type.is_none() && key(&k.columns)
            }
            TableConstraint::ForeignKey(k) => local(&k.foreign_table),
            TableConstraint::Check(_) => true,
            _ => false,
        })
}

fn index(i: &CreateIndex) -> bool {
    i.name.as_ref().is_some_and(local)
        && local(&i.table_name)
        && !i.concurrently
        && !i.r#async
        && matches!(i.using, None | Some(IndexType::BTree | IndexType::GIN))
        && !i.columns.is_empty()
        && i.columns.iter().all(|c| c.operator_class.is_none())
        && i.with.is_empty()
        && i.index_options.is_empty()
        && i.alter_options.is_empty()
}

fn select_body(body: &SetExpr) -> bool {
    match body {
        SetExpr::Select(_) => true,
        SetExpr::Query(q) => select_body(&q.body),
        SetExpr::SetOperation { left, right, .. } => select_body(left) && select_body(right),
        _ => false,
    }
}

fn projection(p: &SelectItem) -> bool {
    match p {
        SelectItem::UnnamedExpr(_) | SelectItem::ExprWithAlias { .. } => true,
        SelectItem::Wildcard(o) => o == &WildcardAdditionalOptions::default(),
        SelectItem::QualifiedWildcard(SelectItemQualifiedWildcardKind::ObjectName(n), o) => {
            local(n) && o == &WildcardAdditionalOptions::default()
        }
        _ => false,
    }
}

fn joins(t: &TableWithJoins) -> bool {
    use JoinOperator::*;
    t.joins.iter().all(|j| {
        !j.global
            && match &j.join_operator {
                Join(c) | Inner(c) | Left(c) | LeftOuter(c) | Right(c) | RightOuter(c) | FullOuter(c)
                | CrossJoin(c) => match c {
                    JoinConstraint::Using(names) | JoinConstraint::UsingAlias(names, _) => {
                        names.iter().all(local)
                    }
                    JoinConstraint::On(_) | JoinConstraint::Natural | JoinConstraint::None => true,
                },
                _ => false,
            }
    })
}

fn assignments(a: &[Assignment]) -> bool {
    a.iter().all(|x| matches!(&x.target, AssignmentTarget::ColumnName(n) if local(n)))
}

fn insert(i: &Insert) -> bool {
    matches!(&i.table, TableObject::TableName(n) if local(n))
        && i.into
        && !i.overwrite
        && !i.replace_into
        && i.or.is_none()
        && !i.ignore
        && i.columns.iter().all(local)
        && i.assignments.is_empty()
        && !i.by_name
        && i.partitioned.is_none()
        && i.settings.is_none()
        && i.format_clause.is_none()
        && i.multi_table_insert_type.is_none()
        && i.output.is_none()
        && i.returning.iter().flatten().all(projection)
        && match &i.on {
            None => true,
            Some(OnInsert::OnConflict(c)) => {
                !matches!(&c.conflict_target, Some(ConflictTarget::OnConstraint(n)) if !local(n))
                    && match &c.action {
                        OnConflictAction::DoNothing => true,
                        OnConflictAction::DoUpdate(u) => assignments(&u.assignments),
                    }
            }
            _ => false,
        }
}

fn function(f: &Function) -> bool {
    local(&f.name)
        && !f.uses_odbc_syntax
        && matches!(f.parameters, FunctionArguments::None)
        && matches!(
            f.name.to_string().to_ascii_lowercase().as_str(),
            "count"
                | "sum"
                | "avg"
                | "min"
                | "max"
                | "bool_and"
                | "bool_or"
                | "string_agg"
                | "abs"
                | "round"
                | "lower"
                | "upper"
                | "length"
                | "char_length"
                | "concat"
                | "replace"
                | "btrim"
                | "left"
                | "right"
                | "coalesce"
                | "nullif"
                | "greatest"
                | "least"
                | "current_date"
                | "current_timestamp"
                | "now"
                | "date_trunc"
                | "to_timestamp"
                | "gen_random_uuid"
                | "row_number"
                | "rank"
                | "dense_rank"
                | "lag"
                | "lead"
                | "json_build_object"
                | "jsonb_build_object"
                | "json_build_array"
                | "jsonb_build_array"
                | "json_agg"
                | "jsonb_agg"
                | "json_object_agg"
                | "jsonb_object_agg"
                | "jsonb_set"
                | "jsonb_typeof"
                | "json_typeof"
                | "jsonb_array_length"
                | "json_array_length"
                | "jsonb_extract_path_text"
                | "json_extract_path_text"
                | "to_json"
                | "to_jsonb"
                | "row_to_json"
        )
        && match &f.args {
            FunctionArguments::None => true,
            FunctionArguments::List(l) => {
                l.args.iter().all(|a| {
                    matches!(a, FunctionArg::Unnamed(FunctionArgExpr::Expr(_) | FunctionArgExpr::Wildcard))
                }) && l.clauses.iter().all(|c| matches!(c, FunctionArgumentClause::OrderBy(_)))
            }
            _ => false,
        }
}

fn expression(e: &Expr) -> bool {
    use Expr::*;
    match e {
        Identifier(_)
        | Value(_)
        | Nested(_)
        | IsNull(_)
        | IsNotNull(_)
        | IsTrue(_)
        | IsFalse(_)
        | IsNotTrue(_)
        | IsNotFalse(_)
        | IsDistinctFrom(..)
        | IsNotDistinctFrom(..)
        | Between { .. }
        | Like { .. }
        | ILike { .. }
        | Case { .. }
        | Exists { .. }
        | Subquery(_)
        | Tuple(_)
        | Trim { .. }
        | Substring { .. } => true,
        In { target: InTarget::List(_) | InTarget::Subquery(_), .. } => true,
        CompoundIdentifier(ids) => ids.len() == 2,
        UnaryOp { op: UnaryOperator::Plus | UnaryOperator::Minus | UnaryOperator::Not, .. } => true,
        BinaryOp { op, .. } => {
            use BinaryOperator::*;
            matches!(
                op,
                Plus | Minus
                    | Multiply
                    | Divide
                    | Modulo
                    | StringConcat
                    | Gt
                    | Lt
                    | GtEq
                    | LtEq
                    | Eq
                    | NotEq
                    | And
                    | Or
                    | Arrow
                    | LongArrow
                    | HashArrow
                    | HashLongArrow
                    | AtArrow
                    | ArrowAt
                    | HashMinus
                    | Question
                    | QuestionAnd
                    | QuestionPipe
            )
        }
        Cast { kind: CastKind::Cast | CastKind::DoubleColon, data_type, format: None, .. } => {
            scalar(data_type)
        }
        TypedString(t) => scalar(&t.data_type),
        Function(f) => function(f),
        _ => false,
    }
}

fn allowed(ok: bool) -> ControlFlow<()> {
    if ok { ControlFlow::Continue(()) } else { ControlFlow::Break(()) }
}

struct Policy<'a> {
    root: &'a Statement,
}
impl Visitor for Policy<'_> {
    type Break = ();
    fn pre_visit_statement(&mut self, s: &Statement) -> ControlFlow<()> {
        allowed(match s {
            Statement::Query(_) | Statement::CreateTable(_) | Statement::CreateIndex(_) => {
                std::ptr::eq(s, self.root)
            }
            Statement::Insert(i) => insert(i),
            Statement::Update(u) => {
                assignments(&u.assignments)
                    && u.table.joins.is_empty()
                    && u.from
                        .iter()
                        .all(|f| matches!(f, UpdateTableFromKind::AfterSet(t) if t.iter().all(joins)))
                    && u.on_cluster.is_none()
                    && u.settings.is_none()
                    && u.output.is_none()
                    && u.returning.iter().flatten().all(projection)
            }
            Statement::Delete(d) => {
                d.tables.is_empty()
                    && matches!(&d.from, FromTable::WithFromKeyword(t) if t.len() == 1 && t[0].joins.is_empty())
                    && d.using.iter().flatten().all(joins)
                    && d.on_cluster.is_none()
                    && d.settings.is_none()
                    && d.output.is_none()
                    && d.returning.iter().flatten().all(projection)
            }
            _ => false,
        })
    }
    fn pre_visit_query(&mut self, q: &Query) -> ControlFlow<()> {
        // Only the outermost WITH ... DML may contain a write. TABLE uses
        // raw names rather than ObjectName in sqlparser; never accept it.
        let outer = matches!(self.root, Statement::Query(root) if std::ptr::eq(q, root.as_ref()));
        allowed(
            q.locks.is_empty()
                && q.for_clause.is_none()
                && q.settings.is_none()
                && q.format_clause.is_none()
                && q.pipe_operators.is_empty()
                && q.with.iter().flat_map(|w| &w.cte_tables).all(|c| alias(&c.alias) && c.from.is_none())
                && (select_body(&q.body)
                    || matches!(&*q.body, SetExpr::Values(_))
                    || outer
                        && matches!(&*q.body, SetExpr::Insert(_) | SetExpr::Update(_) | SetExpr::Delete(_))),
        )
    }
    fn pre_visit_select(&mut self, s: &Select) -> ControlFlow<()> {
        allowed(
            s.into.is_none()
                && s.from.iter().all(joins)
                && s.projection.iter().all(projection)
                && s.lateral_views.is_empty()
                && s.connect_by.is_empty()
                && s.prewhere.is_none()
                && s.qualify.is_none()
                && matches!(s.flavor, SelectFlavor::Standard),
        )
    }
    fn pre_visit_table_factor(&mut self, t: &TableFactor) -> ControlFlow<()> {
        allowed(match t {
            TableFactor::Table {
                name,
                alias: a,
                args: None,
                version: None,
                json_path: None,
                sample: None,
                partitions,
                with_hints,
                index_directives,
                ..
            } => {
                local(name)
                    && a.iter().all(alias)
                    && partitions.is_empty()
                    && with_hints.is_empty()
                    && index_directives.is_empty()
            }
            TableFactor::Derived { alias: a, sample: None, .. } => a.iter().all(alias),
            TableFactor::NestedJoin { alias: a, table_with_joins } => {
                a.iter().all(alias) && joins(table_with_joins)
            }
            _ => false,
        })
    }
    fn pre_visit_relation(&mut self, n: &ObjectName) -> ControlFlow<()> {
        allowed(local(n))
    }
    fn pre_visit_expr(&mut self, e: &Expr) -> ControlFlow<()> {
        allowed(expression(e))
    }
}

fn alias(a: &TableAlias) -> bool {
    a.at.is_none() && a.columns.iter().all(|c| c.data_type.is_none())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn supported() {
        for (op, sql) in [
            ("migrate", "CREATE TABLE items(id bigint primary key,title text not null)"),
            (
                "migrate",
                "CREATE TABLE IF NOT EXISTS events(id bigserial primary key, data jsonb default '{}'::jsonb, ts timestamptz default now())",
            ),
            (
                "migrate",
                "CREATE TABLE t(id bigint generated always as identity primary key, label text default ';')",
            ),
            ("migrate", "CREATE INDEX items_title ON items(title)"),
            (
                "execute",
                "INSERT INTO items(id,title) VALUES($1,$2) ON CONFLICT (id) DO UPDATE SET title=excluded.title",
            ),
            ("execute", "WITH x AS (SELECT 1 AS id) UPDATE items SET title=$1 FROM x WHERE x.id=items.id"),
            ("execute", "DELETE FROM items WHERE id = $1"),
            ("query", "SELECT id,title FROM items ORDER BY id"),
            (
                "open",
                "WITH x AS (SELECT * FROM items) SELECT x.*, e.data->>'name' AS name FROM x JOIN events e ON x.id=e.id",
            ),
            ("one", "SELECT count(*),jsonb_agg(jsonb_build_object('id',id)) FROM items"),
            ("query", "/* comment */ SELECT 'a''b;--', $1::jsonb @> '{\"x\":1}'::jsonb;"),
        ] {
            let out = validate(sql, op).unwrap_or_else(|_| panic!("{sql}"));
            assert_eq!(validate(&out, op).unwrap(), out);
        }
    }
    #[test]
    fn rejects_outside_subset() {
        for sql in [
            "SELECT * FROM public.items",
            "SELECT * FROM t JOIN a USING (public.id)",
            "SELECT * FROM pg_class",
            "SELECT * FROM \"Unum_meta\"",
            "SELECT * FROM information_schema.tables",
            "SELECT current_user",
            "SELECT set_config('role','x',false)",
            "SELECT pg_sleep(1)",
            "SELECT 1; COMMIT",
            "SELECT * FROM dblink('x','y')",
            "SELECT * INTO t FROM items",
            "SELECT * FROM items FOR UPDATE",
            "SELECT 'items'::regclass",
            "SELECT public.lower('x')",
            "WITH t AS (DELETE FROM items RETURNING *) SELECT * FROM t",
            "WITH t AS (TABLE public.x) SELECT * FROM t",
            "SET ROLE x",
            "RESET ALL",
            "BEGIN",
            "COMMIT",
            "DROP TABLE x",
            "CREATE TEMP TABLE t(id int)",
            "CREATE TABLE t AS SELECT 1",
            "CREATE TABLE t(id regclass)",
            "CREATE TABLE t(id int) INHERITS (other.t)",
            "CREATE TABLE t(id int DEFAULT nextval('s'))",
            "CREATE TABLE t(id int REFERENCES other.t)",
            "CREATE INDEX i ON other.t(id)",
            "CREATE INDEX i ON t((evil(id)))",
            "CREATE EXTENSION hstore",
            "CREATE FUNCTION f() RETURNS int AS 'SELECT 1' LANGUAGE SQL",
            "INSERT INTO other.t VALUES(1)",
            "UPDATE items SET x=evil()",
            "DELETE FROM unum_meta",
        ] {
            for op in ["query", "execute", "migrate"] {
                assert!(validate(sql, op).is_err(), "{op}: {sql}");
            }
        }
        assert!(validate("SELECT 1", "execute").is_err());
        assert!(validate("DELETE FROM items", "one").is_err());
        assert!(validate("CREATE TABLE t(id int)", "execute").is_err());
    }
}
