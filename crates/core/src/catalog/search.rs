use super::{Catalog, Entry};
use crate::llm::ToolSpec;
use anyhow::{Result, ensure};
use serde::Deserialize;
use serde_json::{Value, json};

const BUDGET: usize = 12288;

pub(super) fn spec() -> ToolSpec {
    crate::agent::spec(
        "tool_search",
        "Search by capability or exact name. Pass filters directly, not inside arguments. {} lists live namespaces. Use namespace alone to browse, names for exact schemas. Follow next_cursor with the same filters. Does not run or load tools.",
        json!({"type":"object","additionalProperties":false,"properties":{
            "query":{"type":"string","maxLength":256},"namespace":{"type":"string"},"names":{"type":"array","items":{"type":"string"},"maxItems":16},"detail":{"type":"string","enum":["summary","schema"]},"limit":{"type":"integer","minimum":1,"maximum":30},"cursor":{"type":"integer","minimum":0}
        }}),
    )
}

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
struct Search {
    query: String,
    namespace: String,
    names: Vec<String>,
    detail: Option<String>,
    limit: Option<usize>,
    cursor: usize,
}

pub(super) fn bounded_schema(schema: &Value) -> Value {
    if schema.to_string().len() > BUDGET {
        json!({"omitted":"Use tool_search with one exact name"})
    } else {
        schema.clone()
    }
}

// Match concepts symmetrically: integrations can describe tools in a different
// language from the request. Never rewrite an executable name or an exact filter.
fn concept(word: &str) -> &str {
    match word {
        "스케줄" | "예약" | "알림" | "반복" | "일정" | "予約" | "reminder" | "reminders" | "cron"
        | "scheduler" | "scheduling" | "scheduled" | "schedules" => "schedule",
        "작업" | "tasks" | "jobs" | "job" => "task",
        "노트" | "메모" | "メモ" | "note" | "memo" | "memos" => "notes",
        "대화" | "채팅" | "会話" | "チャット" | "chat" | "conversation" | "conversations" => {
            "chats"
        }
        "기록" | "이력" | "내역" | "履歴" => "history",
        "브라우저" | "웹" | "ブラウザ" | "web" => "browser",
        "차단요소" | "팝업" | "오버레이" | "遮蔽" | "blocker" => "blockers",
        "해결" | "해소" | "解消" => "resolve",
        "대화상자" | "확인창" | "ダイアログ" | "dialogs" => "dialog",
        "열기" | "開く" => "open",
        "페이지" | "ページ" => "page",
        "자바스크립트" | "js" => "javascript",
        "리소스" | "resources" => "resource",
        "사용량" => "usage",
        "클릭" | "クリック" => "click",
        "스크린샷" | "화면캡처" | "スクリーンショット" => "screenshot",
        "입력" | "入力" => "type",
        "캡슐" | "カプセル" | "capsules" => "capsule",
        "미리보기" | "プレビュー" => "preview",
        "스킬" | "スキル" | "skills" => "skill",
        "파일" | "ファイル" | "files" => "file",
        "환경" | "環境" | "environment" | "environments" => "env",
        "상태" | "状態" => "status",
        "검색" | "찾기" | "찾아줘" | "찾아" | "検索" | "find" => "search",
        "목록" | "리스트" | "一覧" | "listing" => "list",
        "저장" | "保存" | "remember" => "save",
        "memory" | "기억" => "notes",
        "작성" | "쓰기" | "기록해줘" | "書き込み" => "write",
        "읽기" | "読み取り" => "read",
        "조회" | "확인" | "取得" => "lookup",
        "생성" | "만들기" | "作成" => "create",
        "수정" | "편집" | "編集" => "edit",
        "복사" | "コピー" => "copy",
        "실행" | "実行" | "execute" | "runs" => "run",
        "메일" | "이메일" | "メール" | "email" | "emails" => "mail",
        "메시지" | "messages" => "message",
        "기기" | "디바이스" | "devices" => "device",
        "위치" | "位置" => "location",
        "배송비" | "배송료" | "送料" => "shipping",
        "배송" | "배달" | "配送" | "shipment" => "delivery",
        "추적" | "追跡" | "tracking" => "track",
        "재고" | "在庫" | "inventory" => "stock",
        "환율" | "為替" => "exchange",
        "변환" | "変換" | "conversion" => "convert",
        "계산기" | "계산" | "計算" | "calculator" => "calculate",
        "달력" | "캘린더" | "カレンダー" => "calendar",
        "events" => "event",
        _ => word,
    }
}

fn normalized(word: &str) -> &str {
    // Strip a Korean particle or request ending only when the stem is a known concept.
    let base = concept(word);
    if word.is_ascii() || base != word {
        return base;
    }
    for suffix in ["해주세요", "해줘", "에서", "으로", "의", "을", "를", "이", "가", "에", "은", "는"]
    {
        if let Some(stem) = word.strip_suffix(suffix)
            && concept(stem) != stem
        {
            return concept(stem);
        }
    }
    word
}

fn tokens(text: &str) -> impl Iterator<Item = &str> {
    text.split(|c: char| !c.is_alphanumeric()).filter(|s| !s.is_empty())
}

// Split identifiers such as getStockLevel and listPDFs without splitting
// non-ASCII scripts or dropping digits from a service name.
fn identifier(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut lower = false;
    for c in text.chars() {
        if lower && c.is_ascii_uppercase() {
            out.push(' ');
        }
        lower = c.is_ascii_lowercase();
        out.extend(c.to_lowercase());
    }
    out
}

const MAX_TERMS: usize = 24;

fn terms(q: &str) -> Vec<&str> {
    let mut words = Vec::new();
    for word in tokens(q).map(normalized) {
        if !matches!(
            word,
            "a" | "an" | "the" | "for" | "to" | "of" | "in" | "and" | "please" | "해줘" | "주세요"
        ) && !words.contains(&word)
        {
            words.push(word);
            if words.len() == MAX_TERMS {
                break;
            }
        }
    }
    words
}

fn related(a: &str, b: &str) -> bool {
    matches!(
        (a, b),
        ("save", "write")
            | ("write", "save")
            | ("lookup", "read")
            | ("read", "lookup")
            | ("lookup", "search")
            | ("search", "lookup")
            | ("javascript", "runtime")
            | ("history", "chats")
            | ("chats", "history")
    )
}

// Only break equal relevance scores; this is not an authorization decision.
fn discovery_order(name: &str) -> u8 {
    match name.rsplit('_').next() {
        Some("list") => 0,
        Some("read" | "search" | "get" | "info" | "status") => 1,
        _ => 2,
    }
}

fn qualified_name(name: &str, e: &Entry, query: &str) -> bool {
    let name = name.to_lowercase();
    query == format!("{}.{}", e.namespace.to_lowercase(), name)
        || name.replace("__", ".") == query.replace("__", ".")
}

// A field contributes at most once per distinct query term. A long description
// that mentions a tool many times cannot displace the tool's own name.
fn score(name: &str, e: &Entry, q: &str, words: &[&str]) -> usize {
    if q.is_empty() {
        return 1;
    }
    if name.eq_ignore_ascii_case(q) {
        return 100_000;
    }
    // A qualified name copied from a namespace is a search hint, never an
    // execution alias. Do not let a prefix override explicit namespace filters.
    if q.contains('.') && qualified_name(name, e, q) {
        return 50_000;
    }
    let id = identifier(name);
    let ns = identifier(&e.namespace);
    let desc = e.spec.function.description.to_lowercase();
    let summary = e.summary.to_lowercase();
    let mut weights = [0usize; MAX_TERMS];
    let mut field = |text: &str, weight: usize| {
        for token in tokens(text) {
            let term = normalized(token);
            for (&word, best) in words.iter().zip(&mut weights) {
                if *best >= weight {
                    continue;
                }
                let value = if word == term {
                    weight
                } else if related(word, term) {
                    weight / 2
                } else if word.chars().nth(2).is_some() && token.contains(word) {
                    weight / 4
                } else {
                    continue;
                };
                *best = (*best).max(value);
            }
        }
    };
    field(&id, 32);
    field(&ns, 20);
    field(&desc, 12);
    field(&summary, 6);
    if let Some(keys) = e.spec.function.parameters["properties"].as_object() {
        for (key, prop) in keys {
            field(&identifier(key), 4);
            if let Some(choices) = prop["enum"].as_array() {
                for v in choices.iter().filter_map(Value::as_str) {
                    field(&identifier(v), 16);
                }
            }
        }
    }
    let mut score = weights.iter().sum::<usize>();
    let covered = weights.iter().filter(|&&v| v >= 6).count();
    score += covered * covered * 4;
    if e.namespace.eq_ignore_ascii_case(q) {
        score += 80;
    }
    if !words.is_empty() && q.chars().nth(2).is_some() && name.to_lowercase().contains(q) {
        score += if q.contains(['_', '.', '-']) { 80 } else { 4 };
    }
    score
}

impl Catalog {
    fn ranked(&self, request: &Search) -> Vec<(&String, &Entry)> {
        let q = request.query.trim().to_lowercase();
        let query_id = identifier(request.query.trim());
        let words = terms(&query_id);
        let mut ranked = Vec::new();
        let prefix = format!("{}.", request.namespace);
        for (name, e) in &self.entries {
            if !request.namespace.is_empty()
                && e.namespace != request.namespace
                && !e.namespace.starts_with(&prefix)
            {
                continue;
            }
            let weight = if request.names.is_empty() {
                score(name, e, &q, &words)
            } else {
                usize::from(request.names.contains(name))
            };
            if weight > 0 {
                ranked.push((std::cmp::Reverse(weight), name, e));
            }
        }
        // Namespace browsing and explicit names retain their existing order.
        ranked.sort_by_key(|v| {
            (
                v.0,
                v.2.namespace != request.namespace,
                if !q.is_empty() && request.names.is_empty() { discovery_order(v.1) } else { 0 },
            )
        });
        ranked.into_iter().map(|(_, name, e)| (name, e)).collect()
    }
    pub(super) fn suggestions(&self, name: &str) -> Vec<&String> {
        self.ranked(&Search { query: name.chars().take(256).collect(), ..Default::default() })
            .into_iter()
            .take(3)
            .map(|(n, _)| n)
            .collect()
    }
    pub fn search(&self, args: &Value) -> Result<String> {
        let r: Search = serde_json::from_value(args.clone()).map_err(|_| {
            anyhow::anyhow!("INVALID_ARGUMENTS: call tool_search directly with {{}} or filters such as query, namespace or names; do not wrap in name/arguments")
        })?;
        let browse = r.query.trim().is_empty() && r.names.is_empty() && r.namespace.is_empty();
        let limit = r.limit.unwrap_or(if browse { 30 } else { 6 });
        ensure!(
            (1..=30).contains(&limit)
                && r.names.len() <= 16
                && r.query.chars().count() <= 256
                && matches!(r.detail.as_deref(), None | Some("summary" | "schema")),
            "INVALID_ARGUMENTS: tool_search detail is summary or schema; limit 1..30, up to 16 names or 256 query characters"
        );
        let mut rows = Vec::new();
        let mut size = 0;
        let total = if browse {
            let groups = self.groups();
            let total = groups.len();
            for (ns, (summary, count)) in groups.into_iter().skip(r.cursor).take(limit) {
                let row = json!({"namespace":ns,"description":summary,"tool_count":count});
                size += row.to_string().len();
                if size > BUDGET && !rows.is_empty() {
                    break;
                }
                rows.push(row);
            }
            total
        } else {
            let matches = self.ranked(&r);
            let total = matches.len();
            for (name, e) in matches.into_iter().skip(r.cursor).take(limit) {
                let f = &e.spec.function;
                let mut row = json!({"name":name,"namespace":e.namespace,"description":f.description,"source":e.summary});
                let full = match r.detail.as_deref() {
                    Some("summary") => false,
                    Some("schema") => true,
                    _ => rows.len() < 3 || !r.names.is_empty(),
                };
                if full {
                    row["input_schema"] = f.parameters.clone();
                }
                let exact = r.names.len() == 1;
                if !exact && row.to_string().len() > BUDGET {
                    row = json!({"name":name,"namespace":e.namespace,"hint":"Request this single exact name for the complete schema"});
                }
                size += row.to_string().len();
                if size > BUDGET && !rows.is_empty() {
                    break;
                }
                rows.push(row);
            }
            total
        };
        let next = r.cursor.saturating_add(rows.len());
        let key = if browse { "namespaces" } else { "matches" };
        let mut out = json!({(key):rows,"total":total});
        if !browse && next > r.cursor {
            out["hint"] = json!("Copy name exactly; namespace is a filter only.");
        }

        if next < total {
            out["next_cursor"] = json!(next);
        }
        if total == 0 && r.names.len() == 1 && r.names[0].len() <= 256 {
            // Keep names an exact filter. Only suggest known in-scope names.
            let wanted = r.names[0].to_lowercase();
            let prefix = format!("{}.", r.namespace);
            let suggestions: Vec<_> = self
                .entries
                .iter()
                .filter(|(_, e)| {
                    r.namespace.is_empty() || e.namespace == r.namespace || e.namespace.starts_with(&prefix)
                })
                .filter_map(|(name, e)| qualified_name(name, e, &wanted).then_some(name))
                .take(3)
                .collect();
            if !suggestions.is_empty() {
                out["suggestions"] = json!(suggestions);
                out["hint"] = json!(
                    "No exact match. Search names using a suggested name as-is; do not prepend its namespace."
                );
                return Ok(out.to_string());
            }
        }
        if total == 0 {
            out["hint"] = json!(
                "Try a shorter English keyword or {} for all namespaces (including local services). If a service is absent there too, stop; do not probe environments or user data."
            );
        }
        Ok(out.to_string())
    }
}
