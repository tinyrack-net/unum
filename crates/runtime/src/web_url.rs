use rquickjs::{Ctx, Function};
use url::{Url, form_urlencoded, quirks};

pub(super) fn install(ctx: &Ctx<'_>) -> rquickjs::Result<()> {
    let globals = ctx.globals();
    globals.set("__webUrl", Function::new(ctx.clone(), web_url)?)?;
    globals.set(
        "__webForm",
        Function::new(ctx.clone(), |query: String| {
            form_urlencoded::parse(query.as_bytes())
                .map(|(key, value)| vec![key.into_owned(), value.into_owned()])
                .collect::<Vec<_>>()
        })?,
    )
}

// Keep state in the JS heap. The native side only parses or updates one URL at a time.
fn web_url(input: String, field: String, value: Option<String>) -> Option<String> {
    let url = if field == "parse" {
        let base = value.as_deref().map(Url::parse).transpose().ok()?;
        Url::options().base_url(base.as_ref()).parse(&input).ok()?
    } else {
        let mut url = Url::parse(&input).ok()?;
        let value = value.as_deref()?;
        // Invalid component assignments are ignored, unlike assigning href.
        match field.as_str() {
            "protocol" => _ = quirks::set_protocol(&mut url, value),
            "username" => _ = quirks::set_username(&mut url, value),
            "password" => _ = quirks::set_password(&mut url, value),
            "host" => _ = quirks::set_host(&mut url, value),
            "hostname" => _ = quirks::set_hostname(&mut url, value),
            "port" => _ = quirks::set_port(&mut url, value),
            "pathname" => quirks::set_pathname(&mut url, value),
            "search" => quirks::set_search(&mut url, value),
            "hash" => quirks::set_hash(&mut url, value),
            _ => return None,
        }
        url
    };
    Some(
        serde_json::json!({
            "href": url.as_str(),
            "origin": quirks::origin(&url),
            "protocol": quirks::protocol(&url),
            "username": quirks::username(&url),
            "password": quirks::password(&url),
            "host": quirks::host(&url),
            "hostname": quirks::hostname(&url),
            "port": quirks::port(&url),
            "pathname": quirks::pathname(&url),
            "search": quirks::search(&url),
            "hash": quirks::hash(&url),
        })
        .to_string(),
    )
}
