use super::{ToolSpec, spec};
use serde_json::json;

pub(super) fn specs() -> [ToolSpec; 3] {
    let text = json!({"type":"string"});
    let line = json!({"type":"integer","minimum":1});
    [
        spec(
            "file_write",
            "Create a new immutable UTF-8 Files draft without sending it. Usable by id from any chat. Returns id, name, size and lines. file_edit creates a modified copy; file_send shares by id.",
            json!({"type":"object","required":["name","text"],"additionalProperties":false,
                   "properties":{"name":{"type":"string","minLength":1},"text":text}}),
        ),
        spec(
            "file_edit",
            "Create a NEW text draft from a published or draft Files id. Original unchanged. Returns a NEW id for read, preview, further edits or send. Atomic non-overlapping edits refer to ORIGINAL 1-based inclusive lines. One form each: old/new (unique literal unless all), start_line/end_line/text (empty deletes), after_line/text (0 prepends), or append.",
            json!({"type":"object","required":["id","edits"],"additionalProperties":false,
                "properties":{"id":text,"name":text,"edits":{"type":"array","minItems":1,"maxItems":128,
                    "items":{"type":"object","additionalProperties":false,
                        "properties":{"old":{"type":"string","minLength":1},"new":text,"all":{"type":"boolean"},
                            "start_line":line,"end_line":line,"after_line":{"type":"integer","minimum":0},"text":text,"append":text},
                        "oneOf":[{"required":["old","new"]},{"required":["start_line","text"]},{"required":["after_line","text"]},{"required":["append"]}]
                    }
                }}
            }),
        ),
        spec(
            "file_preview",
            "Inspect a Files id without sharing it. Sends an image to the model. HTML and Markdown use a configured offline browser without external resources. Default is static layout with scripts removed. javascript:true runs an HTML file written with file_write (or edits of one) if the user's permissions allow it, performs actions in order and returns the final screenshot, text, console output, errors and overflow. Each call starts from a fresh page.",
            crate::file_preview::schema(),
        ),
    ]
}

#[test]
fn file_tool_contracts() {
    let [write, edit, preview] = specs();
    for tool in [&write, &edit, &preview] {
        jsonschema::validator_for(&tool.function.parameters).unwrap();
    }
    let valid = |args| jsonschema::is_valid(&edit.function.parameters, &args);
    assert!(valid(
        json!({"id":"a","edits":[{"after_line":0,"text":"x"},{"start_line":2,"text":""},{"old":"a","new":"b"},{"append":"!"}]})
    ));
    assert!(!valid(json!({"id":"a","edits":[{"start_line":0,"text":"x"}]})));
    assert!(!valid(json!({"id":"a","edits":[{"after_line":0,"text":"x","append":"!"}]})));
}
