//! Host prerequisites, not user permissions. Both discovery and dispatch use this
//! classification; a supported operation must still pass policy and resource grants.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Requirement {
    Standard,
    Page(BrowserUse),
    BrowserSession,
    Connect,
    Scheduler,
    UserInput,
    OwnerControl,
    Renderer,
    WorkerChannel,
    ParentChat,
    Dispatcher,
    RuntimeEntry,
}
use Requirement::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum BrowserUse {
    Act,
    Read,
    Close,
}

// Explicit classification even for ordinary built-ins. Dynamic MCP, device and
// installed capsule names come from their scoped registries, not this table.
fn builtin(name: &str) -> Option<Requirement> {
    use BrowserUse::*;
    Some(match name {
        "ask_user"
        | "request_credential"
        | "browser_request_help"
        | "browser_enter_code"
        | "browser_dialog" => UserInput,
        "subagent_notify" => WorkerChannel,
        "goal_create" | "goal_update" | "goal_get" | "goal_control" | "capsule_save" | "capsule_delete"
        | "subagent_run" | "subagent_spawn" | "subagent_list" | "subagent_resume" | "subagent_send"
        | "subagent_wait" | "subagent_read" | "subagent_cancel" => OwnerControl,
        "capsule_capture" => Renderer,
        "instructions_write" | "agent_read" => ParentChat,
        "tool_search" | "tool_execute" => Dispatcher,
        "dry_run"
        | "fetch"
        | "runtime_run"
        | "capsule_list"
        | "capsule_create"
        | "capsule_info"
        | "capsule_write"
        | "capsule_edit"
        | "capsule_delete_file"
        | "capsule_validate"
        | "capsule_read"
        | "capsule_preview" => RuntimeEntry,
        "browser_open" | "browser_popup" | "browser_click" | "browser_select" | "browser_type"
        | "browser_press" | "browser_back" | "browser_resolve" => Page(Act),
        "browser_blockers" | "browser_snapshot" | "browser_wait" | "browser_scroll" => Page(Read),
        "browser_close" => Page(Close),
        "browser_upload"
        | "browser_download"
        | "browser_screenshot"
        | "browser_tabs"
        | "browser_fill_secret" => BrowserSession,
        "mcp_add" => Connect,
        "schedule_list" | "schedule_get" | "schedule_history" | "schedule_create" | "schedule_update"
        | "schedule_pause" | "schedule_resume" | "schedule_run" | "schedule_delete" => Scheduler,
        "time_now" | "device_list" | "env_list" | "env_exec" | "file_copy" | "file_edit" | "file_list"
        | "file_preview" | "file_read" | "file_search" | "file_send" | "file_write" | "notes_read"
        | "notes_write" | "notes_search" | "notes_delete" | "chats_search" | "chats_read" | "skill_list"
        | "skill_tree" | "skill_read" | "skill_edit" | "skill_write" | "skill_move" | "skill_delete" => {
            Standard
        }
        _ => return None,
    })
}

pub(crate) fn required(name: &str) -> Requirement {
    builtin(name).unwrap_or(Standard)
}

pub(crate) fn capsule_callable(name: &str) -> bool {
    let requirement = required(name);
    requirement.is_callable_from_code() && requirement != Connect
}

pub(crate) fn refresh_callable(name: &str) -> bool {
    let req = required(name);
    capsule_callable(name)
        && req.available(true, false, false)
        && (!crate::browser::is_browser_tool(name) || matches!(req, Page(_)))
}

#[test]
fn every_advertised_builtin_has_an_explicit_host_contract() {
    let missing: Vec<_> = crate::agent::builtins()
        .into_iter()
        .map(|t| t.function.name)
        .filter(|n| builtin(n).is_none())
        .collect();
    assert!(missing.is_empty(), "classify new tools before shipping: {missing:?}");
    for spec in crate::agent::builtins() {
        let n = &spec.function.name;
        if refresh_callable(n) {
            assert!(capsule_callable(n), "{n}");
        }
        if capsule_callable(n) {
            assert!(crate::runtime::callable(n), "{n}");
        }
        if required(n) == UserInput {
            assert!(!capsule_callable(n), "{n}");
        }
    }
}

impl Requirement {
    pub(crate) fn available(self, unattended: bool, delegated: bool, renderer: bool) -> bool {
        match self {
            UserInput | OwnerControl => !unattended && !delegated,
            Renderer => !unattended && !delegated && renderer,
            WorkerChannel => delegated && !unattended,
            ParentChat => !delegated,
            Scheduler => !unattended,
            Standard | Page(_) | BrowserSession | Connect | Dispatcher | RuntimeEntry => true,
        }
    }
    pub(crate) fn is_callable_from_code(self) -> bool {
        matches!(self, Standard | ParentChat | Page(_) | BrowserSession | Connect | Scheduler)
    }
}

#[test]
fn input_never_comes_from_automation() {
    for name in
        ["ask_user", "request_credential", "browser_request_help", "browser_enter_code", "browser_dialog"]
    {
        let req = required(name);
        assert!(req.available(false, false, false));
        assert!(!req.available(false, true, true));
        assert!(!req.available(true, false, true));
        assert!(!req.is_callable_from_code());
    }
    for name in ["browser_snapshot", "browser_open", "browser_upload", "browser_download", "file_preview"] {
        assert!(required(name).is_callable_from_code());
        assert!(required(name).available(false, true, false));
    }
}
