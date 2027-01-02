"""Scoped Flutter coverage. Keep policy explicit; unknown inputs stay conservative."""
from pathlib import Path

# Only reviewed nonvisual files bypass the generic screen fallback. Values
# are mandatory even when import scanning is incomplete (channels, assets).
DOMAIN = {
    'device/capture.dart': 'capture_renderer device_capture device_grants static_html',
    'device/this_computer.dart': 'this_computer wsl mac_menu device_grants',
    'device/wsl_discovery.dart': 'wsl this_computer',
    'device/mcp_store.dart': 'mcp_store this_computer',
    'device/update_manifest.dart': 'update_manifest update update_io',
    'device/update_io.dart': 'update_manifest update_io update unattended_update',
    'device/update_release.dart': 'update_manifest update_io update',
    'connection_monitor.dart': 'connection_monitor session_outage',
    'core_client.dart': 'core_client trusted_accounts auth_page device_grants',
    'pages/capture_renderer.dart': 'capture_renderer device_capture static_html',
}
CAPTURE_HELPERS = {'app/test/capture_' + name + '.dart' for name in ('widget', 'scene', 'collections', 'fonts')}
RENDERER_INPUTS = {
    'app/lib/src/pages/capture_renderer.dart', 'app/lib/src/device/capture.dart',
    'app/lib/src/files/static_html.dart', 'app/lib/src/pages/capsule_browser_native.dart',
    'app/lib/src/pages/capsule_browser_web.dart', 'app/lib/src/pages/capsule_browser.dart',
    *('app/web/' + name + '.js' for name in ('capture_renderer', 'capsule_host', 'capsule_layout', 'capsule_action')),
}
SHARED_UI = {'app/lib/main.dart', 'app/test/surface_audit.dart', *(
    'app/lib/src/' + name + '.dart' for name in (
        'settings_framework', 'settings', 'router', 'widgets', 'control_sizes', 'product_layout',
        'shell_layout', 'text_roles', 'action_roles', 'pages/settings_page', 'pages/home_shell'))}
# Common contracts remain selected for every settings feature. Only narrow
# independently reviewed leaf pages, not new pages or shared navigation.
PAGE_TESTS = {
    'capsule_viewer': 'capsule_management capsules capsule_refresh capsule_library',
    'capsule_management': 'capsule_management capsules capsule_create capsule_source_review',
    'capsule_create': 'capsule_management capsules capsule_create',
    'capsules_page': 'capsule_management capsules capsule_create capsule_source_review',
    'notes_page': 'note_layout live_notes_capsules_schedules',
    'about_page': 'about_page',
    'login_page': 'auth_page trusted_accounts',
    'connect_page': 'auth_page trusted_accounts first_connection desktop_pages',
    'setup_page': 'auth_page trusted_accounts first_connection',
    'provider_dialog': 'provider_submission provider_window provider_account provider_feedback',
    'mcp_editor': 'mcp_editor mcp_command mcp_token_submission',
    'mcp_page': 'mcp_entries mcp_command mcp_first_use mcp_save',
    'vault_page': 'vault_replace_submission',
    'schedules_page': 'schedule_history_retry schedule_limits',
    'schedule_editor': 'schedule_history_retry schedule_limits',
}
SETTINGS_CONTRACTS = 'settings_inventory settings_page settings_descriptions settings_surfaces settings_readability'
GROUPS = {
    'chat': 'activity attachments commands file_drop request_card streaming_reply demo demo_scenarios',
    'settings': SETTINGS_CONTRACTS + ' note_layout about_page auth_page demo demo_scenarios',
    'demo': 'demo demo_scenarios',  # legacy explicit target still exercises both files
    'demo_core': 'demo',
}


def flutter(names):
    return {'flutter:' + name for name in names.split()}


def domain(path):
    if path.startswith('app/lib/src/protocol/'):
        return DOMAIN['core_client.dart'] + ' app_protocol'
    return DOMAIN.get(path.removeprefix('app/lib/src/')) if path.startswith('app/lib/src/') else None


def audit(path):
    return path in SHARED_UI or path.startswith(('app/lib/src/demo/', 'app/lib/src/l10n/', 'app/pubspec.'))


def screen(path):
    return (path.startswith(('app/lib/', 'app/pubspec.')) and not domain(path)
            or path in ('scripts/ui/surface_gate.py', 'scripts/ui/header_gate.py'))


def page_tests(path):
    stem = Path(path).stem
    if stem in PAGE_TESTS:
        return flutter(SETTINGS_CONTRACTS + ' ' + PAGE_TESTS[stem] + ' demo_core')
    return flutter(SETTINGS_CONTRACTS + ' note_layout about_page auth_page demo_core')


# Use only registered scenes. Never silently substitute the model settings
# page for an unrelated feature. New pages still get the final broad audit.
PAGE_SCENES = {
    **{s: 'settings.' + s for s in ('about', 'developer', 'agents', 'skills', 'notes',
                                    'capsules', 'mcp', 'files', 'policy', 'vault', 'this-device',
                                    'archive', 'browser')},
    **{s: 'settings.capsules' for s in ('capsule-viewer', 'capsule-management', 'capsule-grid', 'capsule-create')},
    **{s: 'capsules.counter' for s in ('capsule-browser', 'capsule-browser-native', 'capsule-browser-web', 'capsule-browser-stub')},
    **{s: 'settings.skills' for s in ('skill-files', 'asset-documents', 'document-toolbar', 'document-commands')},
    'global-instructions': 'settings.instructions', 'instructions': 'settings.agents', 'mcp-editor': 'mcp.create',
    'schedule-editor': 'settings.scheduled-tasks.edit', 'agent-permissions': 'agents.edit',
    'environments': 'env.default', 'login': 'auth.login', 'setup': 'auth.setup',
    'connect': 'auth.connect', 'schedules': 'settings.scheduled-tasks',
    'chat-settings': 'settings.chat', 'account-editor': 'settings.account',
    'permission-editor': 'settings.policy',
    'project-dialog': 'env.default', 'settings': 'settings.search',
    'home-shell': 'chat.new', 'sidebar-anchor': 'chat.history',
}


def page_scene(stem):
    name = stem.removesuffix('_page').replace('_', '-')
    if name.startswith('provider-') or name == 'llm-fields':
        return 'settings.model'
    return PAGE_SCENES.get(name)
