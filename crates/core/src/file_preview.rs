//! Model-only previews. The transcript references a transient image, never
//! executable markup or a browser session. No publication or chat attachment.
use crate::{agent::Turn, llm::MediaPart};
use anyhow::{Context, Result, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use browser_hub::FileViewport;
use serde::Deserialize;
use serde_json::{Value, json};
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    id: Uuid,
    width: Option<u32>,
    height: Option<u32>,
    dark: Option<bool>,
    scroll_y: Option<u32>,
    open_details: Option<Vec<u32>>,
    javascript: Option<bool>,
    actions: Option<Vec<Value>>,
}

impl Request {
    fn viewport(self) -> Result<FileViewport> {
        ensure!(self.actions.is_none() || self.javascript == Some(true), "actions require javascript:true");
        let view = FileViewport {
            width: self.width.unwrap_or(1024),
            height: self.height.unwrap_or(768),
            dark: self.dark.unwrap_or_default(),
            scroll_y: self.scroll_y.unwrap_or_default(),
            open_details: self.open_details.unwrap_or_default(),
            script: self.javascript.unwrap_or_default().then(|| self.actions.unwrap_or_default()),
        };
        view.validate()?;
        Ok(view)
    }
}

pub(crate) fn schema() -> Value {
    let css = json!({"type":"string","minLength":1,"maxLength":512});
    let value = json!({"type":"string","maxLength":4096});
    let with_value = |kind: &str| json!({"type":"object","additionalProperties":false,"required":[kind,"value"],"properties":{kind:css,"value":value}});
    let actions = json!([
        {"type":"object","additionalProperties":false,"required":["click"],"properties":{"click":css}},
        with_value("fill"), with_value("select"), with_value("expectText")
    ]);
    json!({"type":"object","required":["id"],"additionalProperties":false,"properties":{
        "id":{"type":"string","description":"Published or draft ID. Images take only id. HTML/Markdown up to 2 MiB support the following viewport settings."},
        "width":{"type":"integer","minimum":128,"maximum":2048,"default":1024},
        "height":{"type":"integer","minimum":128,"maximum":2048,"default":768},
        "dark":{"type":"boolean","default":false,"description":"Prefer dark color scheme."},
        "scroll_y":{"type":"integer","minimum":0,"maximum":1000000,"description":"Vertical offset in CSS pixels."},
        "open_details":{"type":"array","maxItems":32,"items":{"type":"integer","minimum":1,"maximum":u32::MAX},"description":"Expand these one-based HTML details elements in document order without clicking. Static previews only."},
        "javascript":{"type":"boolean","default":false,"description":"Run the HTML file's inline scripts. Only files you wrote; follows the user's permissions."},
        "actions":{"type":"array","minItems":1,"maxItems":12,"items":{"oneOf":actions},"description":"With javascript:true, in order: {click:CSS}, {fill:CSS,value}, {select:CSS,value:optionValue}, {expectText:CSS,value:substring}. Each selector must match one visible element. Stops at the first failure."}
    }})
}

/// Scripts run only in HTML the agent wrote itself, never in uploads,
/// environment files or edited copies of them.
pub(crate) async fn runnable(turn: &Turn<'_>, args: &Value) -> Result<()> {
    let request: Request = serde_json::from_value(args.clone())?;
    let files = &turn.server.attachments;
    let file = files.accessible(request.id).await?;
    ensure!(file.mime == "text/html", "JavaScript preview requires an HTML file");
    ensure!(
        files.authored(request.id).await?,
        "JavaScript preview only runs files created with file_write, not uploads, environment files or copies of them"
    );
    ensure!(turn.browsers.configured(), "HTML/Markdown preview needs a configured browser");
    request.viewport().map(|_| ())
}

pub(crate) async fn preview(turn: &Turn<'_>, args: &Value, parts: &mut Vec<MediaPart>) -> Result<String> {
    let request: Request = serde_json::from_value(args.clone())?;
    let files = &turn.server.attachments;
    let id = request.id;
    let file = files.accessible(id).await?;
    if request.javascript == Some(true) {
        runnable(turn, args).await?;
    }
    // Held in memory for this run only, never stored as a file.
    let mut shot = None;
    let (attachment, mime, width, height, layout) = if file.is_image() {
        ensure!(args.as_object().is_some_and(|v| v.len() == 1), "Image preview accepts only id");
        // Validate the actual bytes before recording a history reference.
        let (_, mime, w, h) = files.model_image(id).await?;
        (id, mime.to_owned(), w, h, Value::Null)
    } else {
        ensure!(
            matches!(file.mime.as_str(), "text/html" | "text/markdown"),
            "Preview requires HTML, Markdown or a raster image"
        );
        ensure!(file.size <= FileViewport::MAX_BYTES as u64, "Preview exceeds 2 MiB");
        let view = request.viewport()?;
        ensure!(turn.browsers.configured(), "HTML/Markdown preview needs a configured browser");
        let service = turn.browsers.capture_service()?;
        let source = String::from_utf8(files.bytes(id).await?).context("Expected UTF-8 document")?;
        let (jpeg, layout) = service.file_preview(source, file.mime == "text/markdown", view).await?;
        let bytes = STANDARD.decode(jpeg)?;
        ensure!(bytes.len() <= unum_proto::client::MAX_IMAGE_BYTES, "Preview image too large");
        files.accessible(id).await?;
        let (bytes, mime, w, h) =
            tokio::task::spawn_blocking(move || crate::attachments::prepare_image(&bytes)).await??;
        shot = Some(bytes);
        (Uuid::new_v4(), mime.to_owned(), w, h, layout)
    };
    let part = MediaPart { attachment, mime, width, height, source: Default::default(), data: None };
    if let Some(bytes) = shot {
        files.previews.insert(&part, bytes);
    }
    parts.push(part);
    Ok(json!({"id":id,"representation":"image","width":width,"height":height,"layout":layout}).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn static_viewport_only() -> Result<()> {
        let parse = |opts: Value| -> Result<FileViewport> {
            let mut args = opts;
            args["id"] = json!(Uuid::nil());
            serde_json::from_value::<Request>(args)?.viewport()
        };
        let view = parse(json!({"open_details":[2],"scroll_y":32}))?;
        assert_eq!((view.width, view.height, view.scroll_y), (1024, 768, 32));
        assert_eq!(view.open_details, vec![2]);
        for bad in [
            json!({"width":4096}),
            json!({"height":0}),
            json!({"scroll_y":1000001}),
            json!({"open_details":[0]}),
            json!({"open_details":vec![1;33]}),
            json!({"script":"1"}),
            json!({"actions":[{"click":"#go"}]}),
            json!({"javascript":true,"open_details":[1]}),
            json!({"url":"https://example.invalid"}),
        ] {
            assert!(parse(bad).is_err());
        }
        let run = parse(json!({"javascript":true,"actions":[{"click":"#go"}]}))?;
        assert_eq!(run.script, Some(vec![json!({"click":"#go"})]));
        assert!(parse(json!({"javascript":false}))?.script.is_none());
        let valid = |actions: Value| {
            jsonschema::is_valid(&schema(), &json!({"id":"a","javascript":true,"actions":actions}))
        };
        assert!(valid(json!([{"click":"#a"},{"fill":"#b","value":""},{"expectText":"p","value":"x"}])));
        for bad in [
            json!([]),
            json!([{"fill":"#b"}]),
            json!([{"click":"a","fill":"b","value":"c"}]),
            json!([{"eval":"1"}]),
        ] {
            assert!(!valid(bad));
        }
        Ok(())
    }
}
