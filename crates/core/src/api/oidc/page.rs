//! The browser opened by a native client may have no AGENT session or JS runtime.
use super::random;
use axum::{
    http::{HeaderMap, StatusCode},
    response::{Html, IntoResponse, Response},
};

pub(super) enum Page<'a> {
    Confirm { device: &'a str, code: &'a str, approval: &'a str },
    Approved,
    Declined,
    Failed,
    Expired,
}

fn escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

fn language(headers: &HeaderMap) -> &'static str {
    let mut best = (0., "en");
    for part in headers.get("accept-language").and_then(|h| h.to_str().ok()).unwrap_or_default().split(',') {
        let (tag, weight) = part.split_once(';').unwrap_or((part, "q=1"));
        let weight = weight.trim().strip_prefix("q=").and_then(|q| q.parse::<f32>().ok()).unwrap_or(0.);
        let lang = match tag.trim().split('-').next().unwrap_or_default().to_ascii_lowercase().as_str() {
            "ko" => "ko",
            "ja" => "ja",
            "en" | "*" => "en",
            _ => continue,
        };
        if weight > best.0 && weight <= 1. {
            best = (weight, lang);
        }
    }
    best.1
}

impl Page<'_> {
    pub(super) fn render(self, headers: &HeaderMap) -> Response {
        let lang = language(headers);
        let tr = |en: &'static str, ko: &'static str, ja: &'static str| match lang {
            "ko" => ko,
            "ja" => ja,
            _ => en,
        };
        let back = tr(
            "Return to the app to finish signing in. You can close this tab.",
            "앱으로 돌아가 로그인을 마치세요. 이 탭은 닫아도 됩니다.",
            "アプリに戻ってログインを完了してください。このタブは閉じてもかまいません。",
        );
        let retry = tr(
            "Return to the app and start a new sign-in request.",
            "앱으로 돌아가 로그인을 다시 시작하세요.",
            "アプリに戻って、もう一度ログインしてください。",
        );
        let mut details = String::new();
        let mut status = StatusCode::OK;
        let (title, message, icon) = match self {
            Self::Confirm { device, code, approval } => {
                let device: String = device
                    .chars()
                    .filter(|c| {
                        !c.is_control() && !matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')
                    })
                    .collect();
                let device = if device.trim().is_empty() {
                    tr("Unknown device", "알 수 없는 기기", "不明なデバイス").to_string()
                } else {
                    escape(device.trim())
                };
                let device_label =
                    tr("Requesting device", "로그인을 요청한 기기", "ログインを要求したデバイス");
                let code_label = tr("Confirmation code", "확인 코드", "確認コード");
                let warning = tr(
                    "If you didn’t start this sign-in or the codes don’t match, decline the request.",
                    "직접 요청하지 않았거나 코드가 다르면 거절하세요.",
                    "心当たりがない場合やコードが異なる場合は、拒否してください。",
                );
                let approve = tr("Approve sign-in", "로그인 승인", "ログインを許可");
                let decline = tr("Decline", "거절", "拒否");
                let approval = escape(approval);
                let code = escape(code);
                details = format!(
                    r#"<dl><div><dt>{device_label}</dt><dd><bdi>{device}</bdi></dd></div><div><dt>{code_label}</dt><dd class="code" dir="ltr">{code}</dd></div></dl>
<p class="warning">{warning}</p>
<form method="post" action="/api/auth/oidc/approve" autocomplete="off">
<input type="hidden" name="approval" value='{approval}'>
<button class="secondary" type="submit" formaction="/api/auth/oidc/decline">{decline}</button>
<button type="submit">{approve}</button></form>"#
                );
                (
                    tr("Approve this sign-in?", "로그인을 승인할까요?", "ログインを許可しますか？"),
                    tr(
                        "Check that the code below matches the one in your AGENT app.",
                        "아래 코드가 AGENT 앱에 표시된 코드와 같은지 확인하세요.",
                        "以下のコードが AGENT アプリに表示されたコードと一致することを確認してください。",
                    ),
                    "M12 3 4 6v6c0 5 5 8 8 10 3-2 8-5 8-10V6z M9 12l2 2 4-4",
                )
            }
            Self::Approved => (
                tr("Sign-in approved", "로그인을 승인했습니다", "ログインを許可しました"),
                back,
                "M5 12l4 4L19 6",
            ),
            Self::Declined => (
                tr("Sign-in declined", "로그인을 거절했습니다", "ログインを拒否しました"),
                tr(
                    "This request won’t sign the device in. You can close this tab.",
                    "이 요청으로는 기기에 로그인할 수 없습니다. 이 탭을 닫아도 됩니다.",
                    "このリクエストでデバイスにログインすることはできません。このタブは閉じてもかまいません。",
                ),
                "M6 6l12 12M18 6 6 18",
            ),
            Self::Failed => (
                tr("Sign-in unsuccessful", "로그인하지 못했습니다", "ログインできませんでした"),
                retry,
                "M12 5v9m0 4v1",
            ),
            Self::Expired => {
                status = StatusCode::FORBIDDEN;
                (
                    tr(
                        "Request expired or already used",
                        "만료되었거나 이미 처리된 요청입니다",
                        "期限切れまたは処理済みのリクエストです",
                    ),
                    retry,
                    "M12 7v5l3 2M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0",
                )
            }
        };
        let nonce = random();
        let css = include_str!("page.css");
        let html = format!(
            r#"<!doctype html><html lang="{lang}"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light dark"><title>{title} · AGENT</title><style nonce="{nonce}">{css}</style></head>
<body><main><header><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M10 4l2.2 6L18 12l-5.8 2L10 20l-2-6-6-2 6-2zM19 2v5m-2.5-2.5h5M20 16v4m-2-2h4"/></svg>AGENT</header>
<section><svg class="badge" viewBox="0 0 24 24" aria-hidden="true"><path d="{icon}"/></svg><h1>{title}</h1><p>{message}</p>{details}</section></main></body></html>"#
        );
        (status,[("cache-control","no-store".to_owned()),("referrer-policy","no-referrer".to_owned()),("content-security-policy",format!("default-src 'none'; style-src 'nonce-{nonce}'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'"))],Html(html)).into_response()
    }
}
