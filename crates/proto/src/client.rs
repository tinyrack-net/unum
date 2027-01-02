//! Flutter client <-> core protocol.
//!
//! * REST (JSON) under `/api` for setup, auth, settings and environments.
//! * WebSocket `/ws?token=...` for chat (JSON text frames).

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use uuid::Uuid;

// ---------------------------------------------------------------------------
// Chat
//
// One WebSocket carries one conversation at a time. The client opens a
// conversation (new or existing); the server replays its transcript, then
// streams each turn. Conversations are stored on the server, so a reload or
// another device can continue them.

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ClientToCore {
    Ping,
    ExecuteCommand {
        command: ChatCommand,
        #[serde(default)]
        selection: Option<ModelSelection>,
    },
    /// Switches this connection to a conversation. `id: None` starts a new
    /// one; it is created on the first message. The server answers with
    /// `Opened` and, for an existing conversation, its transcript.
    Open {
        /// Opt in to an initial queue snapshot after Opened.
        #[serde(default)]
        queue: bool,
        #[serde(default)]
        request_id: Option<u64>,
        #[serde(default)]
        selection: Option<ModelSelection>,
        #[serde(default)]
        id: Option<Uuid>,
        /// For a new conversation (`id: None`): the project it belongs to.
        #[serde(default)]
        project: Option<Uuid>,
    },
    QueueAdd {
        id: Uuid,
        text: String,
        #[serde(default)]
        attachments: Vec<Uuid>,
        /// Subset of attachments already visible in this chat. Others must be pending uploads.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        attachment_refs: Vec<Uuid>,
        #[serde(default)]
        steer: bool,
        /// Cancel the foreground and start this message alone before queued work.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        interrupt: bool,
    },
    QueueChange {
        revision: u64,
        action: QueueAction,
        id: Option<Uuid>,
        text: Option<String>,
        index: Option<usize>,
    },
    UserMessage {
        text: String,
        /// Omitted: keep the conversation's model. A new conversation starts
        /// with the default model.
        #[serde(default)]
        selection: Option<ModelSelection>,
        /// Ordered pending upload and existing file IDs, each listed once.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        attachments: Vec<Uuid>,
        /// Subset of attachments already visible in this chat. Others must be pending uploads.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        attachment_refs: Vec<Uuid>,
    },
    /// Asks for the open conversation's context usage with `selection` (or
    /// its own model), without running a turn. Also works for a new
    /// conversation, where only the system prompt and tools count. Answered
    /// with `ContextUsage`.
    Usage {
        #[serde(default)]
        request_id: Option<u64>,
        #[serde(default)]
        selection: Option<ModelSelection>,
    },
    /// Cancels the running turn. Text streamed so far is kept.
    Stop,
    /// Answers a pending [`UserRequest`] of the open conversation.
    Respond {
        request: Uuid,
        response: RequestResponse,
    },
}

// ---------------------------------------------------------------------------
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QueueAction {
    BeginEdit,
    CancelEdit,
    Remove,
    Edit,
    Move,
    Steer,
    Pause,
    Resume,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum QueueMode {
    All,
    OneAtATime,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum SendMode {
    Steer,
    FollowUp,
    Interrupt,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct ChatSettings {
    pub default_send_mode: SendMode,
    pub steering_mode: QueueMode,
    pub follow_up_mode: QueueMode,
}

impl Default for ChatSettings {
    fn default() -> Self {
        Self {
            default_send_mode: SendMode::Steer,
            steering_mode: QueueMode::All,
            follow_up_mode: QueueMode::OneAtATime,
        }
    }
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ChatSettingsPatch {
    pub default_send_mode: Option<SendMode>,
    pub steering_mode: Option<QueueMode>,
    pub follow_up_mode: Option<QueueMode>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingMessage {
    pub id: Uuid,
    pub text: String,
    pub attachments: Vec<Attachment>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub attachment_refs: Vec<Uuid>,
    pub steer: bool,
}

// Context management and slash commands
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "name", rename_all = "snake_case")]
pub enum ChatCommand {
    Compact {
        #[serde(default)]
        instructions: String,
    },
    Help,
    Resume,
    Goal {
        objective: String,
        /// Exact snapshot the user confirmed replacing, never a blanket override.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        replace_goal: Option<Goal>,
    },
    GoalPause,
    GoalResume,
    GoalClear,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GoalStatus {
    Active,
    Paused,
    Blocked,
    Completed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Goal {
    /// Older saved goals have no ID. Timestamps alone cannot distinguish same-second replacements.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<Uuid>,
    pub objective: String,
    pub status: GoalStatus,
    pub continuations: u32,
    pub created_at: u64,
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Checkpoint {
    pub covered_until: usize,
    pub summary: String,
    pub model: String,
    pub before: usize,
    pub after: usize,
    pub created_at: u64,
    pub trigger: String,
}
/// How much of the model's context the next request uses.
///
/// `fixed + history` is the whole request (system prompt, tool definitions
/// and messages); `summary` is the part of `history` taken by an earlier
/// compaction's handoff. History is compacted once it reaches `compact_at`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ContextUsage {
    pub model: String,
    pub window: usize,
    #[serde(default)]
    pub window_source: WindowSource,
    pub fixed: usize,
    pub history: usize,
    pub budget: usize,
    pub summary: usize,
    #[serde(default)]
    pub compact_at: usize,
    /// The provider reported the request size of the latest reply; otherwise
    /// every number is a local token estimate.
    #[serde(default)]
    pub measured: bool,
}

/// Where a context window comes from.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WindowSource {
    /// Set for this conversation or provider/model.
    Configured,
    /// Reported by the provider's model list.
    Provider,
    /// Built-in table of model families.
    Known,
    /// Nothing known; a conservative default.
    #[default]
    Fallback,
}

// Requests from the agent to the user
//
// The agent pauses a turn to ask the user something: approve a tool call,
// pick an option, enter a credential, or connect an account. The request is a
// transcript item, so it survives reloads and shows on every device; the turn
// waits until one device answers.
//
// Secret field values entered in a credential request go straight to the
// vault. The transcript, the model and the events only ever carry the
// resulting secret id.

/// Assigned by the host, never parsed from tool arguments.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ApprovalSubject {
    Agent { id: Uuid, name: String },
    Capsule { id: String },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum RequestKind {
    /// Allow or deny one tool call.
    Approval {
        tool: String,
        arguments: serde_json::Value,
        #[serde(default)]
        remember_chat: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        subject: Option<ApprovalSubject>,
        #[serde(default)]
        remember_tool: bool,
        #[serde(default)]
        remember_service: bool,
        #[serde(default)]
        action: Option<String>,
        /// Why the agent wants to run it, in the user's language.
        summary: String,
    },
    /// Pick one of a few options. No longer sent by `ask_user`; kept so stored
    /// conversations still load.
    Choice { question: String, options: Vec<String> },
    /// One or more questions shown one at a time. Answered with `Answers`.
    Questions { questions: Vec<Question> },
    /// Connect an MCP server the agent added: sign in (OAuth) or enter a
    /// token. The client calls the MCP REST API to do it and then answers.
    McpConnect { server: Uuid, title: String, url: String, auth: crate::mcp::McpAuth },
    /// A connected service asks the user something while running a tool
    /// (MCP elicitation, form mode). Not for secrets: services must use
    /// `McpLink` for those.
    McpForm {
        /// Service title.
        server: String,
        message: String,
        fields: Vec<FormField>,
    },
    /// A connected service asks the user to finish something on its own
    /// page (MCP elicitation, URL mode), e.g. to enter a key or approve a
    /// payment there.
    McpLink { server: String, message: String, url: String },
    /// Hand the current page to the user. The agent explains what to do in
    /// the chat; the card only names the site.
    BrowserHelp { conversation: Uuid, origin: String, public_key: [u8; 32] },
    /// A one-time code for a field the agent picked on the current page.
    /// Only browser-hub holds the private key. Which code it is (app, text
    /// message, email...) is the agent's to explain in the chat.
    Verification { origin: String, public_key: [u8; 32] },
    /// Several saved sign-ins fit the page: which one to use. Answered with
    /// `Choose`.
    AccountChoice { origin: String, accounts: Vec<String> },
    /// Enter credentials for a site or service. Stored in the vault.
    Credential {
        /// Human name, e.g. "GitHub".
        name: String,
        /// Ordered suggestions, never authority to register a browser login.
        #[serde(default)]
        origins: Vec<String>,
        fields: Vec<CredentialField>,
        /// A successful save immediately continues the browser sign-in.
        #[serde(default)]
        sign_in: bool,
        /// `login` (site sign-in) or `api_token`.
        secret_kind: crate::vault::SecretKind,
    },
}

/// One question of a [`RequestKind::Questions`].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Question {
    pub question: String,
    #[serde(default)]
    pub options: Vec<String>,
    /// Several options may be selected.
    #[serde(default)]
    pub multiple: bool,
    /// The user may type an answer of their own. Always set for new questions.
    #[serde(default)]
    pub other: bool,
}

/// The answer to one [`Question`]. Nothing selected and no text: skipped.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct QuestionAnswer {
    #[serde(default)]
    pub selected: Vec<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub other: Option<String>,
}

/// One field of an [`RequestKind::McpForm`], from the server's JSON schema.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FormField {
    pub name: String,
    pub label: String,
    #[serde(default)]
    pub description: Option<String>,
    /// `string`, `number`, `integer`, `boolean`, `choice` or `multi_choice`.
    pub kind: String,
    #[serde(default)]
    pub required: bool,
    /// For choices: (value, label).
    #[serde(default)]
    pub options: Vec<(String, String)>,
    #[serde(default)]
    pub default: Option<serde_json::Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CredentialField {
    /// Key stored in the vault, e.g. `username`, `password`, `token`.
    pub name: String,
    pub label: String,
    /// Masked input; never echoed anywhere.
    #[serde(default)]
    pub secret: bool,
    #[serde(default)]
    pub optional: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum RequestResponse {
    Approve,
    ApproveCapsule,
    ApproveChat,
    ApproveService,
    ApproveTool,
    Deny,
    Choose {
        option: usize,
    },
    /// One answer per question of a `Questions` request, in order.
    Answers {
        answers: Vec<QuestionAnswer>,
    },
    Verification {
        sealed_code: Vec<u8>,
    },
    /// Field name -> value. Consumed by core and sent to the vault.
    Credential {
        fields: std::collections::BTreeMap<String, String>,
    },
    /// An MCP connect request was completed (the client connected the
    /// server through the REST API first).
    Connected,
    /// Failed attempt; never include credentials or raw errors.
    ConnectionFailed,
    /// Answers an MCP form: field name -> value.
    Form {
        values: serde_json::Map<String, serde_json::Value>,
    },
    /// The user finished the page of an MCP link request.
    Done,
    /// The user declined (closes any request kind).
    Dismiss,
}

/// What became of a request, as stored in the transcript.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum RequestState {
    Pending,
    Approved,
    Denied,
    Chosen {
        option: usize,
    },
    /// The answers to a `Questions` request.
    Replied {
        answers: Vec<QuestionAnswer>,
    },
    /// Credential stored in the vault under this id.
    Stored {
        secret: Uuid,
    },
    /// MCP server connected.
    Connected,
    ConnectionFailed,
    /// MCP form or link answered (the values are not kept).
    Answered,
    Dismissed,
    /// The turn ended (stop, error) before an answer.
    Cancelled,
}

/// Live state, not model history. Never send partial arguments or reasoning text.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Compacting,
    Preparing,
    Reasoning,
    Generating,
    Executing,
    Reviewing,
    Responding,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Activity {
    pub phase: Phase,
    pub tool: Option<String>,
    pub started_at: u64,
    pub updated_at: u64,
}

#[derive(Debug, Deserialize)]
pub struct ChatOptions {
    #[serde(default)]
    pub compact_runs: bool,
    #[serde(default)]
    pub paged_items: bool,
    /// Strict item windows, including partial turns.
    #[serde(default)]
    pub bounded_items: bool,
    /// With bounded_items, count collapsed work as one display row.
    #[serde(default)]
    pub lazy_tools: bool,
}

#[derive(Debug, Deserialize)]
pub struct TranscriptQuery {
    pub before: usize,
    pub limit: Option<usize>,
    /// Strict item windows, including partial turns.
    #[serde(default)]
    pub bounded_items: bool,
    /// With bounded_items, count collapsed work as one display row.
    #[serde(default)]
    pub lazy_tools: bool,
}

#[derive(Debug, Serialize)]
pub struct TranscriptPage {
    pub item_start: usize,
    /// Number of user entries strictly before item_start.
    pub turn_start: usize,
    pub items: Vec<TranscriptItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum CoreToClient {
    Pong,
    GoalChanged {
        goal: Option<Goal>,
    },
    QueueChanged {
        revision: u64,
        paused: bool,
        pending: Vec<PendingMessage>,
    },
    QueueEditing {
        id: Uuid,
    },
    QueueAck {
        id: Uuid,
        #[serde(skip_serializing_if = "Option::is_none")]
        message: Option<String>,
    },
    QueueError {
        message: String,
    },
    QueueApplied {
        id: Uuid,
        item: TranscriptItem,
        steer: bool,
    },
    SubagentBatch {
        runs: Vec<crate::subagents::Run>,
    },
    /// Invalidate active and archived conversation lists on every device.
    ConversationsChanged {},
    Subagent {
        run: crate::subagents::Run,
    },
    /// The fixed prompt or model settings changed; refresh the active selection.
    ContextChanged,
    ContextUsage {
        #[serde(default)]
        request_id: Option<u64>,
        #[serde(default)]
        revision: u64,
        #[serde(default)]
        id: Option<Uuid>,
        usage: ContextUsage,
    },
    Compacted {
        checkpoint: Checkpoint,
    },
    CommandResult {
        text: String,
    },
    /// Answer to `Open`. `items` is the transcript so far; `running` is true
    /// when a turn of this conversation is still in progress.
    Opened {
        #[serde(default)]
        goal: Option<Goal>,
        #[serde(default)]
        request_id: Option<u64>,
        #[serde(default)]
        revision: u64,
        #[serde(default)]
        usage: Option<ContextUsage>,
        #[serde(default)]
        id: Option<Uuid>,
        #[serde(default)]
        item_start: usize,
        #[serde(default)]
        turn_start: usize,
        /// Model of the latest user message, even outside this window.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        latest_route: Option<TurnModel>,
        /// Live controls preceding item_start. Never count these as rows.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        pending_requests: Vec<TranscriptItem>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        active_runs: Vec<crate::subagents::Run>,
        /// Internal: retain successful delegation result suppression across the cut.
        #[serde(skip)]
        pending_delegations: Vec<Uuid>,
        items: Vec<TranscriptItem>,
        running: bool,
        #[serde(default)]
        result_seq: u64,
        activity: Option<Activity>,
    },
    Activity {
        activity: Activity,
    },
    Thought {
        seconds: u64,
    },
    /// Reasoning text the provider returned, raw or summarized. Display only.
    SummaryDelta {
        id: Uuid,
        text: String,
    },
    /// A conversation was created by the first message of a new chat.
    Created {
        conversation: ConversationSummary,
    },
    /// Start of an assistant message. Text follows as `AssistantDelta`.
    AssistantStart,
    AssistantDelta {
        text: String,
        /// A final empty delta attaches measurements to the latest assistant text.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        usage_calls: Vec<UsageCall>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        usage_total: Option<Box<UsageTotal>>,
    },
    ToolCall {
        id: Uuid,
        name: String,
        arguments: serde_json::Value,
        /// Unix seconds when the call started. Absent from older servers.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        started_at: Option<u64>,
    },
    ToolResult {
        id: Uuid,
        ok: bool,
        output: String,
    },
    /// The agent asks the user something and waits.
    Request {
        id: Uuid,
        request: RequestKind,
    },
    AssistantAttachment {
        file: Attachment,
    },
    /// An image for the user (a browser screenshot).
    Image {
        mime: String,
        /// Base64.
        data: String,
        size: Option<(u32, u32)>,
    },
    /// A request was answered (on this or another device) or cancelled.
    RequestUpdated {
        id: Uuid,
        state: RequestState,
    },
    /// The agent finished handling the last user message.
    TurnDone {
        /// The turn was cancelled with `Stop`.
        #[serde(default)]
        stopped: bool,
        #[serde(default)]
        result_seq: u64,
    },
    Error {
        message: String,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "mode", rename_all = "snake_case")]
pub enum ModelSelection {
    /// Sent by older clients. Same as omitting the selection.
    Default,
    Agent {
        agent_id: Uuid,
    },
    Pinned {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        agent_id: Option<Uuid>,
        provider: Uuid,
        model: String,
        #[serde(default)]
        context_window: Option<usize>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effort: Option<String>,
    },
}

/// The model a turn used. The conversation keeps it for later turns.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnModel {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<Uuid>,
    pub provider: Uuid,
    pub model: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_window: Option<usize>,
    /// The conversation's own thinking level. None inherits the agent's, then
    /// the model's configured level, then the provider's behavior.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
}

/// One completed generation, in request order. Input includes cache reads and
/// writes; output includes reasoning. Missing measurements are not zeroes.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct UsageCall {
    pub model: String,
    pub input: Option<usize>,
    pub output: Option<usize>,
    pub cache_read: Option<usize>,
    pub cache_creation: Option<usize>,
    pub reasoning: Option<usize>,
}

/// Inclusive snapshot through this answer, independent of transcript paging.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct UsageTotal {
    pub responses: usize,
    pub input: Option<usize>,
    pub output: Option<usize>,
    pub cache_read: Option<usize>,
    pub cache_creation: Option<usize>,
    pub reasoning: Option<usize>,
    /// Only calls reporting both a positive input and a valid read count.
    pub paired_input: usize,
    pub paired_read: usize,
    pub partial: bool,
}

/// One entry of a stored transcript, as the client renders it.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum TranscriptItem {
    /// Display only. Fetch [start, start + count) without lazy_tools for detail.
    #[serde(skip_deserializing)]
    ToolGroup {
        id: Uuid,
        start: usize,
        count: usize,
        tools: usize,
        failed: usize,
    },
    Subagent {
        run: crate::subagents::Run,
    },
    Compacted {
        checkpoint: Checkpoint,
    },
    Thought {
        seconds: u64,
    },
    Summary {
        id: Uuid,
        text: String,
    },
    User {
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        route: Option<TurnModel>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        attachments: Vec<Attachment>,
    },
    Assistant {
        text: String,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        usage_calls: Vec<UsageCall>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        usage_total: Option<Box<UsageTotal>>,
    },
    Tool {
        id: Uuid,
        name: String,
        arguments: serde_json::Value,
        #[serde(default)]
        ok: Option<bool>,
        #[serde(default)]
        output: Option<String>,
        /// Unix seconds when the call started. Absent from older transcripts.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        started_at: Option<u64>,
    },
    Error {
        message: String,
    },
    Request {
        id: Uuid,
        request: RequestKind,
        state: RequestState,
    },
    AssistantAttachment {
        file: Attachment,
    },
    Image {
        mime: String,
        data: String,
        #[serde(default)]
        size: Option<(u32, u32)>,
    },
}

// ---------------------------------------------------------------------------
// File timeline. A zero-day policy means unlimited retention.
#[derive(Serialize, Deserialize)]
pub struct FileRetention {
    pub days: i64,
}
#[derive(Serialize, Deserialize)]
pub struct FileKeep {
    pub kept: bool,
}
#[derive(Serialize, Deserialize)]
pub struct FileTransfer {
    pub transfer_id: String,
    pub file: Attachment,
    pub conversation: String,
    pub title: Option<String>,
    pub received: bool,
    pub sent_at: i64,
    pub expires_at: Option<i64>,
    pub kept: bool,
}
#[derive(Serialize, Deserialize)]
pub struct FileTimeline {
    pub days: i64,
    pub count: i64,
    pub bytes: i64,
    pub transfers: Vec<FileTransfer>,
    /// Transfer count (including resends), distinct from stored object count.
    pub matches: i64,
    pub next_cursor: Option<String>,
}

/// GET /files. Summary omits transfers. Filters combine by intersection,
/// except formats which form a union. Cursors retain the expiry cutoff.
#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct FileTimelineQuery {
    pub q: String,
    pub filters: String,
    pub deleted_label: String,
    pub summary: bool,
    pub limit: Option<u32>,
    pub cursor: Option<String>,
}

/// GET /conversations/{id}/files. Open around a selected attachment or
/// follow a cursor in either direction, always returning transcript order.
#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct GalleryQuery {
    pub around: Option<Uuid>,
    pub limit: Option<u32>,
    pub cursor: Option<String>,
}

#[derive(Serialize, Deserialize)]
pub struct GalleryPage {
    pub items: Vec<Attachment>,
    pub start: i64,
    pub total: i64,
    pub previous_cursor: Option<String>,
    pub next_cursor: Option<String>,
}

// Attachments
//
// Files the user sends with a message. The client uploads new files first
// (`POST /api/attachments?name=...`, raw body), shows it as pending, and
// names the returned ids in `UserMessage::attachments`. Sending binds them
// to the conversation. Existing visible IDs in `attachment_refs` keep their
// original binding. Forks share the same files; deleting a conversation
// does not delete files. Uploads never sent expire.
// Images go to the model as images (resized to fit the model); other files
// are listed to the agent, which reads them with `file_read`.

/// Most attachments in one message.
pub const MAX_ATTACHMENTS: usize = 10;
/// Largest image upload, before it is resized for the model.
pub const MAX_IMAGE_BYTES: usize = 20 * 1024 * 1024;
/// Largest other file.
pub const MAX_FILE_BYTES: usize = 32 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Attachment {
    pub id: Uuid,
    /// File name as uploaded, for display and for the agent.
    pub name: String,
    /// Media type the server detected (`image/png`, `application/pdf`, ...).
    pub mime: String,
    pub size: u64,
    // Keep the existing wire format and previously persisted transcripts readable.
    #[serde(flatten)]
    pub metadata: AttachmentMetadata,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AttachmentMetadata {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub removal: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
}

impl Attachment {
    pub fn is_image(&self) -> bool {
        self.metadata.width.is_some()
    }
}

/// Zero-based user turn in the append-only conversation.
#[derive(Debug, Deserialize)]
pub struct BranchRequest {
    pub turn: usize,
    pub regenerate: bool,
    /// Regeneration only. Omitted fields preserve the original turn.
    pub edited_text: Option<String>,
    /// Original attachment IDs to retain in source order; [] removes all.
    pub keep_attachments: Option<Vec<Uuid>>,
}

/// `GET /api/conversations/page`. Omitting project selects only global conversations.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ConversationPageQuery {
    pub project: Option<Uuid>,
    pub cursor: Option<String>,
    /// Defaults to 50; valid range is 1..=200.
    pub limit: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConversationPage {
    /// Only on the first global page. Never counted in items or the cursor.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub main: Option<ConversationSummary>,
    pub items: Vec<ConversationSummary>,
    pub next_cursor: Option<String>,
}

/// `GET /api/conversations` (newest first) and `GET /api/conversations/{id}/summary`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConversationSummary {
    /// Permanent global conversation; not user-manageable.
    #[serde(default)]
    pub is_main: bool,
    pub id: Uuid,
    pub title: String,
    pub created_at: u64,
    pub updated_at: u64,
    /// The project it belongs to; None for a global conversation.
    #[serde(default)]
    pub project: Option<Uuid>,
}

/// Search archived titles and project names. Cursors are scoped to the search.
#[derive(Debug, Default, Deserialize)]
pub struct ArchiveQuery {
    #[serde(default)]
    pub q: String,
    pub cursor: Option<String>,
    pub limit: Option<u32>,
}

/// `GET /api/conversations/archived/count`: count project archives or preview retention.
#[derive(Debug, Deserialize)]
pub struct ArchiveCountQuery {
    pub project: Option<Uuid>,
    pub days: Option<i64>,
}

/// `GET /api/conversations/{id}/archive`: omit before for the latest page.
#[derive(Debug, Deserialize)]
pub struct ArchiveTranscriptQuery {
    pub before: Option<usize>,
    pub limit: Option<usize>,
    /// Strict item windows, including partial turns.
    #[serde(default)]
    pub bounded_items: bool,
    /// With bounded_items, count collapsed work as one display row.
    #[serde(default)]
    pub lazy_tools: bool,
}

/// `GET /api/conversations/archived`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ArchiveList {
    pub days: i64,
    pub conversations: Vec<ArchivedConversation>,
    pub next_cursor: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ArchivedConversation {
    pub conversation: ConversationSummary,
    /// The project may not be loaded in the client sidebar.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_name: Option<String>,
    /// Unix seconds.
    pub archived_at: i64,
}

/// `PUT /api/conversations/retention`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PutArchiveRetention {
    pub days: i64,
    pub max_deletions: i64,
}

/// A folder in an environment the agent works in (`GET /api/projects`).
/// Its conversations default to that environment and folder, and
/// read the folder's AGENTS.md and skills.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Project {
    pub id: Uuid,
    pub name: String,
    pub env: String,
    /// Absolute path in the environment.
    pub path: String,
    pub created_at: u64,
    pub updated_at: u64,
}

/// `GET /api/projects?limit=100`. No parameters retains the legacy array.
#[derive(Debug, Default, Deserialize)]
pub struct ProjectPageQuery {
    pub cursor: Option<String>,
    pub limit: Option<u32>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct ProjectPage {
    pub items: Vec<Project>,
    pub next_cursor: Option<String>,
}

/// `POST /api/projects`, `PUT /api/projects/{id}` (name only on update).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PutProject {
    /// With this flag path is the parent and name is one new folder.
    #[serde(default)]
    pub create_folder: bool,
    pub name: String,
    #[serde(default)]
    pub env: String,
    #[serde(default)]
    pub path: String,
}

// ---------------------------------------------------------------------------
// Setup and auth

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AuthMode {
    Password,
    Mixed,
    Oidc,
}

#[derive(Deserialize)]
pub struct OidcStart {
    pub challenge: String,
    pub device_name: String,
    pub native: bool,
    #[serde(default)]
    pub select_account: bool,
}
#[derive(Serialize)]
pub struct OidcStarted {
    pub authorization_url: String,
    pub transaction_id: String,
    pub confirmation: String,
}
#[derive(Deserialize)]
pub struct OidcExchange {
    pub transaction_id: String,
    pub verifier: String,
    pub code: Option<String>,
}
#[derive(Deserialize)]
pub struct OidcCallback {
    pub state: String,
    pub code: Option<String>,
}
#[derive(Deserialize)]
pub struct OidcApproval {
    pub approval: String,
}
#[derive(Serialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum OidcResult {
    Pending,
    Setup { setup_ticket: String },
    SignedIn(AuthResponse),
}

/// Exact direct app/core contract, independent of package releases. Bump on
/// incompatible changes; regenerate with the command in status.g.dart.
pub const APP_PROTOCOL_VERSION: u32 = 1;

// Keep serde and the Dart generator on the same field declarations. No
// generator metadata or code is needed in production builds.
macro_rules! status_record {
    ($(#[$doc:meta])* pub struct $name:ident {
        $($(#[$attr:meta])* pub $field:ident: $ty:ty,)*
    }) => {
        $(#[$doc])*
        #[derive(Debug, Clone, Serialize, Deserialize)]
        pub struct $name {
            $($(#[$attr])* pub $field: $ty,)*
        }
        #[cfg(test)]
        impl $name {
            const DART_RECORD: (&'static str, &'static [(&'static str, &'static str)]) = (
                stringify!($name), &[$((stringify!($field), stringify!($ty)),)*],
            );
        }
    };
}

status_record! {
    pub struct AuthStatus {
        pub mode: AuthMode,
        pub display_name: Option<String>,
    }
}

status_record! {
    /// `GET /api/status` (public).
    pub struct ServerStatus {
        pub protocol_version: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pub setup_connect_origin: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pub setup_mobile_supported: Option<bool>,
        pub auth: AuthStatus,
        pub name: String,
        pub version: String,
        /// False until first-run setup is completed.
        pub configured: bool,
        /// LLM defaults from the server environment, used to pre-fill setup.
        pub llm_defaults: LlmDefaults,
    }
}

status_record! {
    pub struct LlmDefaults {
        pub presets: Vec<LlmPreset>,
        pub base_url: String,
        pub model: String,
        /// The server environment provides an API key.
        pub has_key: bool,
    }
}

#[cfg(test)]
mod dart;

/// How a connection is offered and edited.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LlmKind {
    ApiKey,
    Local,
    Account,
    Custom,
}

/// The server owns a preset's transport. Only a local preset takes an address.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LlmPreset {
    pub id: String,
    pub name: String,
    pub kind: LlmKind,
    pub base_url: String,
    pub protocol: String,
    pub auth: String,
    pub auth_header: String,
    pub header_templates: BTreeMap<String, String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LlmModelOverride {
    pub context_window: usize,
}

/// `GET /api/settings/providers/{id}/options?model=`: what one model accepts.
#[derive(Debug, Serialize, Deserialize)]
pub struct ModelOptions {
    /// None when support is unknown, empty when the model has no levels.
    pub efforts: Option<Vec<String>>,
    /// The level configured for this model in the provider's settings.
    pub default_effort: Option<String>,
    pub automatic_window: Option<AutomaticWindow>,
    pub automatic_input: Option<usize>,
    pub automatic_output: Option<usize>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct AutomaticWindow {
    pub window: usize,
    pub window_source: WindowSource,
}

/// `code` beside the `error` message when a connection cannot be made.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConnectionErrorCode {
    KeyRejected,
    /// Worth retrying.
    Unreachable,
    SignInFailed,
    /// Check the connection again.
    DraftExpired,
    Invalid,
}

/// Proof of a first-run setup attempt. Accepted only while the server is unconfigured.
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SetupAccess {
    pub setup_code: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub setup_ticket: Option<String>,
}

/// `POST /api/llm/connections/account/{vendor}/start`
#[derive(Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AccountStart {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub setup: Option<SetupAccess>,
}

#[derive(Serialize, Deserialize)]
pub struct AccountStarted {
    pub url: String,
}

/// What to connect to. Credentials are write-only and go straight to Vault.
#[derive(Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum LlmConnection {
    Preset {
        preset: String,
        /// Local presets only.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        base_url: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        api_key: Option<String>,
    },
    Account {
        vendor: String,
        callback: String,
    },
    Custom {
        base_url: String,
        protocol: String,
        auth: String,
        #[serde(default)]
        auth_header: String,
        #[serde(default)]
        header_templates: BTreeMap<String, String>,
        #[serde(default)]
        extra_body: serde_json::Map<String, serde_json::Value>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        api_key: Option<String>,
        /// Secret headers.
        #[serde(default)]
        headers: BTreeMap<String, String>,
    },
    /// The endpoint and key from the server environment, during setup only.
    Server {},
    /// List the models of an existing draft again, without a new sign-in.
    Draft {
        draft_id: Uuid,
    },
}

/// `POST /api/llm/connections/check`: authenticate and list models without
/// changing any saved connection.
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CheckConnection {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub setup: Option<SetupAccess>,
    /// The saved connection this draft will replace.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replace: Option<Uuid>,
    /// With `replace`: keep the saved secret set. Requires the same endpoint
    /// and authentication.
    #[serde(default)]
    pub keep_credentials: bool,
    pub connection: LlmConnection,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ModelListing {
    Ok,
    /// The user has to enter a model ID.
    Unsupported,
    /// Signed in, but the list could not be read now. Check the draft again.
    Unreachable,
}

/// The draft is single use and expires. It never contains a credential.
#[derive(Debug, Serialize, Deserialize)]
pub struct CheckedConnection {
    pub draft_id: Uuid,
    pub models: Vec<String>,
    pub listing: ModelListing,
}

/// `POST /api/settings/providers`. The name is chosen automatically when omitted.
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SaveConnection {
    pub draft_id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// A model of this connection to start new chats with.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_model: Option<String>,
}

/// `PATCH /api/settings/providers/{id}`. Omitted fields keep their value.
#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchLlmProvider {
    /// Empty restores the server default. Explicit null is not a version.
    #[serde(default, skip_serializing_if = "Option::is_none", deserialize_with = "present_string")]
    pub codex_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_overrides: Option<BTreeMap<String, LlmModelOverride>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_input_overrides: Option<BTreeMap<String, usize>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_output_overrides: Option<BTreeMap<String, usize>>,
    /// Default thinking levels by model ID.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_efforts: Option<BTreeMap<String, String>>,
    /// A checked replacement for the endpoint or credentials.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub draft_id: Option<Uuid>,
}

fn present_string<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    String::deserialize(d).map(Some)
}

/// The transport fields are the effective ones, resolved by the server.
#[derive(Serialize, Deserialize)]
pub struct LlmProviderView {
    /// Saved override, not the effective value.
    #[serde(default)]
    pub codex_version: Option<String>,
    /// Only Codex accounts advertise version support.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub codex_default_version: Option<String>,
    pub id: Uuid,
    pub name: String,
    pub kind: LlmKind,
    /// The preset or account vendor; absent for a custom connection.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preset: Option<String>,
    pub base_url: String,
    pub protocol: String,
    pub auth: String,
    pub auth_header: String,
    pub header_templates: BTreeMap<String, String>,
    pub extra_body: serde_json::Map<String, serde_json::Value>,
    pub model_overrides: BTreeMap<String, LlmModelOverride>,
    #[serde(default)]
    pub model_input_overrides: BTreeMap<String, usize>,
    #[serde(default)]
    pub model_output_overrides: BTreeMap<String, usize>,
    pub model_efforts: BTreeMap<String, String>,
    pub automatic_windows: BTreeMap<String, AutomaticWindow>,
    #[serde(default)]
    pub automatic_inputs: BTreeMap<String, usize>,
    #[serde(default)]
    pub automatic_outputs: BTreeMap<String, usize>,
    pub key_source: String,
    pub header_names: Vec<String>,
}

/// `PUT /api/settings/providers/default`: the model new chats start with, and
/// the one a chat moves to when its provider is removed.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DefaultModel {
    pub provider: Uuid,
    pub model: String,
}

#[derive(Serialize, Deserialize)]
pub struct LlmProviders {
    pub presets: Vec<LlmPreset>,
    pub providers: Vec<LlmProviderView>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_model: Option<DefaultModel>,
}

/// Check the setup code without contacting any model provider.
#[derive(Serialize, Deserialize)]
pub struct SetupCheck {
    pub setup_ticket: Option<String>,
    pub setup_code: String,
}

/// Public directory entry. Passwords, reset codes and session data are separate.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Account {
    pub id: Uuid,
    pub has_password: bool,
    pub has_oidc: bool,
    pub email: String,
    pub display_name: String,
    pub role: String,
    pub status: String,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateAccount {
    pub email: String,
    pub display_name: String,
    pub role: String,
    pub password: String,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AccountPatch {
    pub email: Option<String>,
    pub display_name: Option<String>,
    pub role: Option<String>,
    pub status: Option<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProfilePatch {
    pub email: Option<String>,
    pub display_name: Option<String>,
}

#[derive(Serialize, Deserialize)]
pub struct PasswordResetCode {
    pub code: String,
}

#[derive(Serialize, Deserialize)]
pub struct ResetPasswordRequest {
    pub email: String,
    pub code: String,
    pub password: String,
}

/// A checked connection to save as part of setup.
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SetupConnection {
    pub draft_id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    pub default_model: String,
}

/// `POST /api/setup` (public, requires the setup code from the server logs).
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SetupRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub external_services: Option<crate::connect::SetupExternalServices>,
    pub email: String,
    pub permission_mode: Option<crate::policy::Mode>,
    pub setup_ticket: Option<String>,
    pub setup_code: String,
    pub password: String,
    /// Omit to connect a model later.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub connection: Option<SetupConnection>,
    pub device_name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LoginRequest {
    pub email: String,
    pub password: String,
    pub device_name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuthResponse {
    pub token: String,
    pub session: SessionView,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RenameSession {
    pub name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionView {
    pub auth_method: String,
    pub id: Uuid,
    pub name: String,
    pub created_at: u64,
    pub last_seen: u64,
    /// The session making the request.
    pub current: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChangePasswordRequest {
    pub current_password: String,
    pub new_password: String,
}

/// Compare counters only within the same server lifetime.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResourceVersions {
    pub instance_id: Uuid,
    pub projects: u64,
    pub conversations: u64,
    #[serde(default)]
    pub collections: BTreeMap<String, u64>,
    /// Only on a single, scoped files event. Snapshots and gaps require full invalidation.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_conversation: Option<Uuid>,
}

/// Existing clients expect all conversation IDs in the initial snapshot.
#[derive(Debug, Default, Deserialize)]
pub struct ActivityOptions {
    #[serde(default)]
    pub sparse: bool,
}

/// `/api/events` is a server-only stream of committed sidebar state, not chat content.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ActivityEvent {
    Heartbeat {
        resources: ResourceVersions,
    },
    ResourcesChanged {
        resources: ResourceVersions,
    },
    /// Transient metadata only; no tool arguments, tokens or transcript.
    Progress {
        id: Uuid,
        turn_id: Uuid,
        phase: Phase,
    },
    Snapshot {
        activities: Vec<ConversationActivity>,
        resources: ResourceVersions,
    },
    Changed {
        activity: ConversationActivity,
        notify: Option<ActivityNotification>,
        elapsed_ms: Option<u64>,
    },
    Removed {
        id: Uuid,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ActivityNotification {
    Completed,
    Failed,
    Waiting,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConversationState {
    Running,
    Waiting,
    #[default]
    Idle,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TurnOutcome {
    Completed,
    Failed,
    Stopped,
    Interrupted,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ConversationActivity {
    pub id: Uuid,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project: Option<Uuid>,
    pub state: ConversationState,
    pub outcome: Option<TurnOutcome>,
    pub result_seq: u64,
    pub read_seq: u64,
    pub started_at_ms: Option<u64>,
    pub turn_id: Option<Uuid>,
    pub revision: u64,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct ReadConversation {
    pub result_seq: u64,
}

#[test]
fn conversation_invalidation_has_no_payload() {
    assert_eq!(
        serde_json::to_value(CoreToClient::ConversationsChanged {}).unwrap(),
        serde_json::json!({"type": "conversations_changed"})
    );
}

#[test]
fn queue_wire_contract() {
    use serde_json::{from_value, json, to_value};
    let id = Uuid::nil();
    for kind in ["user_message", "queue_add"] {
        let other = Uuid::new_v4();
        let frame =
            json!({"type":kind,"id":id,"text":"test","attachments":[other,id],"attachment_refs":[id]});
        let encoded = to_value(from_value::<ClientToCore>(frame).unwrap()).unwrap();
        assert_eq!(encoded["attachments"], json!([other, id]));
        assert_eq!(encoded["attachment_refs"], json!([id]));
    }
    let change = json!({"type":"queue_change","revision":3,"action":"move","id":id,"index":0});
    assert!(matches!(
        from_value::<ClientToCore>(change).unwrap(),
        ClientToCore::QueueChange { action: QueueAction::Move, index: Some(0), text: None, .. }
    ));
    let add = json!({"type":"queue_add","id":id,"text":"message","attachments":[],"steer":true});
    assert_eq!(to_value(from_value::<ClientToCore>(add.clone()).unwrap()).unwrap(), add);
    assert_eq!(
        to_value(CoreToClient::QueueAck { id, message: None }).unwrap(),
        json!({"type":"queue_ack","id":id})
    );
    let item = TranscriptItem::User { text: "hello".into(), route: None, attachments: vec![] };
    let interrupt =
        json!({"type":"queue_add","id":id,"text":"now","attachments":[],"steer":false,"interrupt":true});
    assert_eq!(to_value(from_value::<ClientToCore>(interrupt.clone()).unwrap()).unwrap(), interrupt);
    let patch: ChatSettingsPatch = from_value(json!({"defaultSendMode":"interrupt"})).unwrap();
    assert_eq!(patch.default_send_mode, Some(SendMode::Interrupt));
    let applied = to_value(CoreToClient::QueueApplied { id, item, steer: true }).unwrap();
    assert_eq!(applied["type"], "queue_applied");
    assert_eq!(applied["item"]["type"], "user");
}

/// GET /api/search. Offset is per kind, not a transcript position.
#[derive(Debug, Default, Deserialize)]
#[serde(default)]
pub struct SearchQuery {
    pub q: String,
    pub scope: SearchScope,
    pub offset: usize,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SearchScope {
    #[default]
    All,
    Chat,
    Note,
    File,
    Project,
    Capsule,
    Skill,
    Schedule,
    Env,
    Mcp,
}

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct SearchPage {
    pub items: Vec<SearchHit>,
    pub more: Vec<SearchScope>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct SearchHit {
    pub kind: SearchScope,
    pub id: String,
    pub title: String,
    pub detail: String,
    pub snippet: String,
    pub project: Option<Uuid>,
    /// Latest matching message's absolute zero-based transcript position.
    pub index: Option<usize>,
    /// Number of matching visible user/assistant entries; zero for metadata hits.
    pub count: usize,
}

#[test]
fn goal_wire_contract() {
    use serde_json::{from_value, json, to_value};
    for command in [
        json!({"name":"goal", "objective":"test"}),
        json!({"name":"goal", "objective":"next", "replace_goal":{
            "id":"09c343e8-c27b-4ed5-bddd-438c31a65a1c", "status":"paused", "objective":"test",
            "continuations":0, "created_at":123, "reason":null
        }}),
        json!({"name":"goal_pause"}),
        json!({"name":"goal_resume"}),
        json!({"name":"goal_clear"}),
    ] {
        assert_eq!(to_value(from_value::<ChatCommand>(command.clone()).unwrap()).unwrap(), command);
    }
    let opened: CoreToClient = from_value(json!({"type":"opened", "running":false, "items":[]})).unwrap();
    assert!(matches!(opened, CoreToClient::Opened { goal: None, .. }));
    for goal in [
        json!(null),
        json!({"status":"active", "objective":"test", "continuations":0, "created_at":123, "reason":null}),
    ] {
        let change = json!({"type":"goal_changed", "goal":goal});
        assert_eq!(to_value(from_value::<CoreToClient>(change.clone()).unwrap()).unwrap(), change);
    }
}

#[cfg(test)]
#[test]
fn auth_requests_require_email() {
    let body = serde_json::json!({"password":"", "device_name":"test", "setup_code":""});
    assert!(serde_json::from_value::<SetupRequest>(body.clone()).is_err());
    assert!(serde_json::from_value::<LoginRequest>(body).is_err());
}
