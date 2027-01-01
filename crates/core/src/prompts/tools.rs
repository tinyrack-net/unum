use super::{Builtin, PromptKind};

pub(super) const TOOLS: Builtin = Builtin {
    active: |_| true,
    id: "tools",
    kind: PromptKind::Dynamic,
    // Each line brings its own break, so any subset of tools reads cleanly.
    lead: "",
    tail: "",
    variables: &[
        "environments",
        "devices",
        "capsules",
        "ask_user",
        "env_list",
        "env_exec",
        "device_list",
        "time_now",
        "request_credential",
        "tool_search",
        "tool_execute",
        "runtime_run",
        "capsule_create",
        "capsule_authoring",
    ],
    content: "{{#if environments}}\n\
Environments are user-paired systems with independent filesystems. Service paths belong to the advertised execution environment. Users operate their environments. Report broken or disconnected environments; never repair, reset or back them up.{{/if}}{{#if env_list}}\n\
env_list reports environment names, purposes and connection states.{{/if}}{{#if env_exec}}\n\
env_exec runs shell commands in the target environment. Ask before destructive commands.{{/if}}{{#if devices}}\n\
Devices are Unum clients, distinct from shell environments. Nothing remote enables device access.{{/if}}{{#if device_list}}\n\
device_list reports online devices and locally enabled capabilities.{{/if}}{{#if time_now}}\n\
time_now reports the current time in UTC or a specified time zone. Server time does not imply the user's time zone.{{/if}}{{#if request_credential}}\n\
The credential store is Vault (볼트, ボールト). Credentials go through request_credential; only the Vault ID is returned.{{/if}}{{#if tool_search}}\n\
Discover available tools with tool_search({}) or tool_search({query}). Never wrap tool_search.{{/if}}{{#if tool_execute}}\n\
Call tool_execute({name,arguments}) using the exact tool name, not the namespace.{{/if}}{{#if runtime_run}}\n\
Code mode (runtime_run) runs JavaScript with access to permitted tools.{{/if}}{{#if capsules}}\n\
A capsule (캡슐, カプセル) is a saved JavaScript project with optional UI and agent tools. Runs are stateless; only temporary in-memory state is available.{{/if}}{{#if capsule_create}}\n\
capsule_create creates an automation capsule.{{/if}}{{#if capsule_authoring}}\n\
Clarify ambiguous capsule or external app requests before installing or replacing anything.{{/if}}{{#if ask_user}}\n\
Before opening a user input form, briefly explain what is needed and why; the form has no explanation.{{/if}}",
};

pub(super) const BROWSER: Builtin = Builtin {
    active: |s| s.tools.prefix("browser_"),
    id: "browser",
    kind: PromptKind::Dynamic,
    lead: "\n\n",
    tail: "\n",
    variables: &["browser_click", "browser_type", "browser_snapshot", "browser_profiles"],
    content: "Browser: the user chooses between alternative sign-in methods.{{#if browser_click}} browser_click({ref}).{{/if}}{{#if browser_type}} browser_type({ref,text}). Filling a field may advance the page.{{/if}}{{#if browser_snapshot}} browser_snapshot({format:'dom'}) returns numbered refs.{{/if}}{{#if browser_profiles}}\n\
Each browser profile has its own sign-ins and site data. Every call passes a profile ID. Names and descriptions are the user's labels for choosing one. Profiles (ID · name · when to use):\n\
{{browser_profiles}}{{/if}}",
};
