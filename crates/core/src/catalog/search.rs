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

fn terms(q: &str) -> Vec<&str> {
    q.split(|c: char| !c.is_alphanumeric())
        .filter(|s| !s.is_empty())
        .take(24)
        .map(|s| match s {
            "예약" | "알림" | "반복" | "일정" | "予約" | "reminders" | "cron" => "schedule",
            "노트" | "메모" | "メモ" => "notes",
            "대화" | "채팅" | "会話" | "チャット" | "conversation" | "conversations" | "history" => {
                "chats"
            }
            "브라우저" | "웹" | "ブラウザ" => "browser",
            "캡슐" | "カプセル" => "capsule",
            "스킬" | "スキル" => "skill",
            "파일" | "ファイル" => "file",
            "검색" | "検索" => "search",
            "작성" | "쓰기" | "저장" => "write",
            "읽기" | "조회" => "read",
            "메일" | "이메일" | "メール" => "mail",
            "기기" => "device",
            "위치" => "location",
            "생성" => "create",
            _ => s,
        })
        .collect()
}

fn score(name: &str, e: &Entry, q: &str, words: &[&str]) -> usize {
    if q.is_empty() {
        return 1;
    }
    let n = name.to_lowercase();
    if n == q {
        return 10000;
    }
    let ns = e.namespace.to_lowercase();
    let desc = format!("{} {}", e.summary, e.spec.function.description).to_lowercase();
    let keys = e.spec.function.parameters["properties"].as_object();
    let mut total = if n.contains(q) {
        500
    } else if ns == q {
        250
    } else {
        0
    };
    for w in words {
        total += if n.contains(w) {
            20
        } else if ns.contains(w) {
            12
        } else if desc.contains(w) {
            5
        } else if keys.is_some_and(|p| p.keys().any(|k| k.to_lowercase().contains(w))) {
            2
        } else {
            0
        };
    }
    total
}

impl Catalog {
    fn ranked(&self, request: &Search) -> Vec<(&String, &Entry)> {
        let q = request.query.trim().to_lowercase();
        let words = terms(&q);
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
        ranked.sort_by_key(|v| (v.0, v.2.namespace != request.namespace));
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
        let r: Search = serde_json::from_value(args.clone()).map_err(|_|anyhow::anyhow!("INVALID_ARGUMENTS: call tool_search directly with {{}} or filters such as query, namespace or names; do not wrap in name/arguments"))?;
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
        if next < total {
            out["next_cursor"] = json!(next);
        }
        if total == 0 {
            out["hint"] = json!(
                "Try a shorter English keyword or {} for all namespaces (including local services). If a service is absent there too, stop; do not probe environments or user data."
            );
        }
        Ok(out.to_string())
    }
}
