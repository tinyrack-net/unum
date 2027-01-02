#include "capsule_desktop.h"

#include <cstring>

#ifdef UNUM_CAPSULE_WEBKIT
#include <glib/gstdio.h>
#include <webkit2/webkit2.h>

#include <string>
#endif

namespace {

#ifdef UNUM_CAPSULE_WEBKIT
// Flutter authorizes the revision/session and supplies a trusted shell, never
// guest markup. The sandboxed srcdoc cannot access the top document. WebKit's
// native handlers are otherwise visible in *every* frame, so register only in
// an isolated world and relay strings on the top document, not window messages.
constexpr char kWorld[] = "UnumCapsuleHost";
constexpr char kRelay[] = R"JS(
  document.addEventListener('unum-capsule-send', event => {
    if (typeof event.detail === 'string')
      window.webkit.messageHandlers.UnumCapsule.postMessage(event.detail);
  });
)JS";
constexpr char kShim[] = R"JS(
  Object.defineProperty(window, 'webkit', {value: {messageHandlers: {
    UnumCapsule: {postMessage(data) {
      if (typeof data !== 'string') throw new TypeError();
      document.dispatchEvent(new CustomEvent('unum-capsule-send', {detail:data}));
    }}
  }}});
)JS";
constexpr char kPolicy[] =
    "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
    "img-src data: blob:; font-src data:; frame-src about:; connect-src 'none'; "
    "base-uri 'none'; form-action 'none'; worker-src 'none'; object-src 'none'";
// Compile before loading anything. Navigation policy alone misses subresources.
constexpr char kRules[] = R"JSON([
  {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
  {"trigger":{"url-filter":"^about:blank$"},"action":{"type":"ignore-previous-rules"}},
  {"trigger":{"url-filter":"^about:srcdoc$"},"action":{"type":"ignore-previous-rules"}},
  {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
  {"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}}
])JSON";

struct Host {
  GtkWidget* overlay;
  FlMethodChannel* channel;
  WebKitWebView* view = nullptr;
  std::string id;
  GdkRectangle pixels{};
  bool shell = false;
  bool committed = false;
  bool frame = false;
};

Host* owner(gpointer view) {
  return static_cast<Host*>(g_object_get_data(G_OBJECT(view), "unum-capsule"));
}

void send(Host* host, const char* method, const char* data = nullptr) {
  g_autoptr(FlValue) args = fl_value_new_map();
  fl_value_set_string_take(args, "id", fl_value_new_string(host->id.c_str()));
  if (data) fl_value_set_string_take(args, "data", fl_value_new_string(data));
  fl_method_channel_invoke_method(host->channel, method, args, nullptr, nullptr,
                                  nullptr);
}

void close_view(Host* host, bool failed) {
  auto* view = host->view;
  if (!view) return;
  host->view = nullptr;
  g_object_set_data(G_OBJECT(view), "unum-capsule", nullptr);
  auto* manager = webkit_web_view_get_user_content_manager(view);
  g_signal_handlers_disconnect_by_data(manager, host);
  webkit_user_content_manager_unregister_script_message_handler_in_world(
      manager, "UnumCapsule", kWorld);
  // Keep the policy handler in place until destruction, but revoke its owner.
  g_signal_handlers_disconnect_by_data(view, host);
  webkit_web_view_stop_loading(view);
  if (failed) send(host, "stopped");
  host->id.clear();
  // Don't destroy WebKit from inside a policy or load signal.
  auto* widget = GTK_WIDGET(view);
  g_object_ref(widget);
  gtk_widget_hide(widget);
  // Destruction also unparents the child. Do not change the overlay child
  // list while GTK may be iterating it during a draw.
  g_idle_add_full(G_PRIORITY_HIGH_IDLE, [](gpointer data) -> gboolean {
    gtk_widget_destroy(GTK_WIDGET(data));
    return G_SOURCE_REMOVE;
  }, widget, g_object_unref);
}

gboolean position(GtkOverlay* overlay, GtkWidget* child, GdkRectangle* rect,
                  Host* host) {
  if (child != GTK_WIDGET(host->view)) return FALSE;
  int scale = gtk_widget_get_scale_factor(GTK_WIDGET(overlay));
  auto p = host->pixels;
  *rect = {p.x / scale, p.y / scale, MAX(1, p.width / scale),
           MAX(1, p.height / scale)};
  return TRUE;
}

gboolean decide(WebKitWebView* view, WebKitPolicyDecision* decision,
                WebKitPolicyDecisionType type, gpointer) {
  auto* host = owner(view);
  if (!host) {
    webkit_policy_decision_ignore(decision);
    return TRUE;
  }
  if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
    auto* action = webkit_navigation_policy_decision_get_navigation_action(
        WEBKIT_NAVIGATION_POLICY_DECISION(decision));
    const char* uri = webkit_uri_request_get_uri(
        webkit_navigation_action_get_request(action));
    if (!host->shell && !g_strcmp0(uri, "about:blank")) {
      host->shell = true;
      return FALSE;
    }
    if (host->shell && !host->frame && !g_strcmp0(uri, "about:srcdoc")) {
      host->frame = true;
      return FALSE;
    }
  } else if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE) {
    auto* response = WEBKIT_RESPONSE_POLICY_DECISION(decision);
    const char* uri = webkit_uri_request_get_uri(
        webkit_response_policy_decision_get_request(response));
    if ((!g_strcmp0(uri, "about:blank") || !g_strcmp0(uri, "about:srcdoc")) &&
        webkit_response_policy_decision_is_mime_type_supported(response))
      return FALSE;
  }
  webkit_policy_decision_ignore(decision);
  close_view(host, true);
  return TRUE;
}

void message(WebKitUserContentManager*, WebKitJavascriptResult* result,
             Host* host) {
  auto* value = webkit_javascript_result_get_js_value(result);
  if (!host->committed || !value || !jsc_value_is_string(value))
    return close_view(host, true);
  g_autofree char* data = jsc_value_to_string(value);
  if (!data || strlen(data) > 512 * 1024) return close_view(host, true);
  send(host, "message", data);
}

struct Pending {
  WebKitWebView* view;
  std::string html;
  std::string directory;
};

void filtered(GObject* store, GAsyncResult* result, gpointer data) {
  auto* pending = static_cast<Pending*>(data);
  g_autoptr(WebKitUserContentFilter) filter =
      webkit_user_content_filter_store_save_finish(
          WEBKIT_USER_CONTENT_FILTER_STORE(store), result, nullptr);
  auto* view = pending->view;
  if (auto* host = owner(view)) {
    if (filter) {
      webkit_user_content_manager_add_filter(
          webkit_web_view_get_user_content_manager(view), filter);
      webkit_web_view_load_html(view, pending->html.c_str(), nullptr);
    } else {
      close_view(host, true);
    }
  }
  // Only static rules are stored. The compiled filter remains mapped.
  const char* path = pending->directory.c_str();
  g_autoptr(GDir) dir = g_dir_open(path, 0, nullptr);
  if (dir) {
    while (const char* name = g_dir_read_name(dir)) {
      g_autofree char* file = g_build_filename(path, name, nullptr);
      g_unlink(file);
    }
  }
  g_rmdir(path);
  g_object_unref(view);
  delete pending;
}

bool start(Host* host, const char* html) {
  g_autoptr(WebKitWebContext) context = webkit_web_context_new_ephemeral();
  webkit_web_context_set_sandbox_enabled(context, TRUE);
  if (!webkit_web_context_get_sandbox_enabled(context)) return false;
  // No system proxy, PAC, fallback or destination exceptions. Even speculative
  // HTTP connections should go only to an unusable local endpoint.
  g_autoptr(WebKitNetworkProxySettings) proxy =
      webkit_network_proxy_settings_new("http://127.0.0.1:0", nullptr);
  if (!proxy) return false;
  webkit_website_data_manager_set_network_proxy_settings(
      webkit_web_context_get_website_data_manager(context),
      WEBKIT_NETWORK_PROXY_MODE_CUSTOM, proxy);
  g_signal_connect(context, "download-started", G_CALLBACK(+[](
      WebKitWebContext*, WebKitDownload* download, gpointer) {
    webkit_download_cancel(download);
  }), nullptr);
  g_autoptr(WebKitSettings) settings = webkit_settings_new();
  webkit_settings_set_enable_webrtc(settings, FALSE);
  webkit_settings_set_enable_media_stream(settings, FALSE);
  webkit_settings_set_enable_media(settings, FALSE);
  webkit_settings_set_enable_page_cache(settings, FALSE);
  webkit_settings_set_javascript_can_open_windows_automatically(settings, FALSE);
  webkit_settings_set_javascript_can_access_clipboard(settings, FALSE);
  webkit_settings_set_allow_file_access_from_file_urls(settings, FALSE);
  webkit_settings_set_allow_universal_access_from_file_urls(settings, FALSE);
  webkit_settings_set_enable_developer_extras(settings, FALSE);
  g_object_set(settings, "enable-dns-prefetching", FALSE, nullptr);

  g_autoptr(WebKitUserContentManager) manager = webkit_user_content_manager_new();
  g_signal_connect(manager, "script-message-received::UnumCapsule",
                   G_CALLBACK(message), host);
  if (!webkit_user_content_manager_register_script_message_handler_in_world(
          manager, "UnumCapsule", kWorld)) return false;
  g_autoptr(WebKitUserScript) relay = webkit_user_script_new_for_world(
      kRelay, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
      WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START, kWorld, nullptr, nullptr);
  g_autoptr(WebKitUserScript) shim = webkit_user_script_new(
      kShim, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
      WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START, nullptr, nullptr);
  webkit_user_content_manager_add_script(manager, relay);
  webkit_user_content_manager_add_script(manager, shim);

  g_autofree char* dir = g_dir_make_tmp("unum-capsule-XXXXXX", nullptr);
  if (!dir) return false;
  auto* view = WEBKIT_WEB_VIEW(g_object_new(
      WEBKIT_TYPE_WEB_VIEW, "web-context", context, "settings", settings,
      "user-content-manager", manager, "default-content-security-policy",
      kPolicy, nullptr));
  host->view = view;
  host->shell = host->committed = host->frame = false;
  g_object_set_data(G_OBJECT(view), "unum-capsule", host);
  g_signal_connect(view, "decide-policy", G_CALLBACK(decide), nullptr);
  // Substitute HTML can commit without a navigation-action callback.
  g_signal_connect(view, "load-changed", G_CALLBACK(+[](
      WebKitWebView* web, WebKitLoadEvent event, Host* h) {
    if (event != WEBKIT_LOAD_COMMITTED) return;
    if (h->committed || g_strcmp0(webkit_web_view_get_uri(web), "about:blank"))
      return close_view(h, true);
    h->shell = h->committed = true;
  }), host);
  g_signal_connect(view, "load-failed", G_CALLBACK(+[](
      WebKitWebView*, WebKitLoadEvent, const char*, GError*, Host* h) -> gboolean {
    close_view(h, true);
    return TRUE;
  }), host);
  g_signal_connect(view, "web-process-terminated", G_CALLBACK(+[](
      WebKitWebView*, WebKitWebProcessTerminationReason, Host* h) {
    close_view(h, true);
  }), host);
  g_signal_connect(view, "permission-request", G_CALLBACK(+[](
      WebKitWebView*, WebKitPermissionRequest* request, gpointer) -> gboolean {
    webkit_permission_request_deny(request);
    return TRUE;
  }), nullptr);
  g_signal_connect(view, "run-file-chooser", G_CALLBACK(+[](
      WebKitWebView*, WebKitFileChooserRequest* request, gpointer) -> gboolean {
    webkit_file_chooser_request_cancel(request);
    return TRUE;
  }), nullptr);
  g_signal_connect(view, "context-menu", G_CALLBACK(+[](
      WebKitWebView*, WebKitContextMenu*, GdkEvent*, WebKitHitTestResult*,
      gpointer) -> gboolean { return TRUE; }), nullptr);
  g_signal_connect(view, "script-dialog", G_CALLBACK(+[](
      WebKitWebView*, WebKitScriptDialog*, gpointer) -> gboolean {
    return TRUE;
  }), nullptr);
  // Never supply a new WebView for a popup. Also reject native file drops.
  gtk_drag_dest_unset(GTK_WIDGET(view));
  gtk_overlay_add_overlay(GTK_OVERLAY(host->overlay), GTK_WIDGET(view));
  gtk_widget_show(GTK_WIDGET(view));
  g_autoptr(WebKitUserContentFilterStore) store =
      webkit_user_content_filter_store_new(dir);
  g_autoptr(GBytes) source = g_bytes_new_static(kRules, sizeof(kRules) - 1);
  webkit_user_content_filter_store_save(store, "deny", source, nullptr, filtered,
      new Pending{WEBKIT_WEB_VIEW(g_object_ref(view)), html, dir});
  return true;
}

const char* text(FlValue* args, const char* key) {
  FlValue* value = fl_value_lookup_string(args, key);
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value) : nullptr;
}

bool bounds(Host* host, FlValue* args, int minimum = 1) {
  auto number = [args](const char* key, int min, int* out) {
    auto* value = fl_value_lookup_string(args, key);
    if (!value || fl_value_get_type(value) != FL_VALUE_TYPE_INT) return false;
    auto n = fl_value_get_int(value);
    if (n < min || n > 65535) return false;
    *out = static_cast<int>(n);
    return true;
  };
  auto& p = host->pixels;
  return number("x", -65535, &p.x) && number("y", -65535, &p.y) &&
         number("width", minimum, &p.width) && number("height", minimum, &p.height);
}

bool reply(Host* host, const char* data) {
  if (!data) return false;
  size_t n = strlen(data);
  size_t body = strspn(data, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/");
  if (!n || n > 4 * 1024 * 1024 || n % 4 || n - body > 2 ||
      strspn(data + body, "=") != n - body) return false;
  g_autofree char* script = g_strdup_printf("window.unumCapsuleReply('%s');void 0", data);
  webkit_web_view_evaluate_javascript(host->view, script, -1, nullptr, nullptr,
      nullptr, [](GObject* obj, GAsyncResult* result, gpointer) {
        g_autoptr(JSCValue) value = webkit_web_view_evaluate_javascript_finish(
            WEBKIT_WEB_VIEW(obj), result, nullptr);
        auto* host = owner(obj);
        if (!value && host) close_view(host, true);
      }, nullptr);
  return true;
}

bool dispatch(Host* host, const char* method, FlValue* args) {
  if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) return false;
  const char* id = text(args, "id");
  if (!id || !*id) return false;
  if (!strcmp(method, "start")) {
    close_view(host, host->id != id);
    host->id = id;
    auto* html = text(args, "html");
    if (html && *html && bounds(host, args) && start(host, html)) return true;
    send(host, "stopped");
    host->id.clear();
    return false;
  }
  if (!host->view || host->id != id) return true;  // stale view
  if (!strcmp(method, "close")) {
    close_view(host, false);
    return true;
  }
  if (!strcmp(method, "bounds") && bounds(host, args, 0)) {
    gtk_widget_set_visible(GTK_WIDGET(host->view),
                           host->pixels.width > 0 && host->pixels.height > 0);
    gtk_widget_queue_resize(host->overlay);
    return true;
  }
  if (!strcmp(method, "reply") && reply(host, text(args, "data"))) return true;
  close_view(host, true);
  return false;
}
#endif

void call(FlMethodChannel*, FlMethodCall* call, gpointer data) {
  const char* method = fl_method_call_get_name(call);
  if (!strcmp(method, "supported")) {
    g_autoptr(FlValue) supported = fl_value_new_bool(data != nullptr);
    fl_method_call_respond_success(call, supported, nullptr);
    return;
  }
#ifdef UNUM_CAPSULE_WEBKIT
  auto* host = static_cast<Host*>(data);
  if (dispatch(host, method, fl_method_call_get_args(call))) {
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  fl_method_call_respond_error(call, "capsule", "Capsule view failed", nullptr, nullptr);
#else
  fl_method_call_respond_not_implemented(call, nullptr);
#endif
}

}  // namespace

void capsule_desktop_attach(GtkWindow* window, FlView* view) {
  auto* messenger = fl_engine_get_binary_messenger(fl_view_get_engine(view));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  auto* channel = fl_method_channel_new(messenger, "net.tinyrack.unum/capsule-desktop",
                                        FL_METHOD_CODEC(codec));
#ifdef UNUM_CAPSULE_WEBKIT
  auto* overlay = gtk_overlay_new();
  gtk_container_add(GTK_CONTAINER(overlay), GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), overlay);
  gtk_widget_show(overlay);
  auto* host = new Host{overlay, channel, nullptr, {}};
  g_signal_connect(overlay, "get-child-position", G_CALLBACK(position), host);
  fl_method_channel_set_method_call_handler(channel, call, host, nullptr);
  g_signal_connect(overlay, "destroy", G_CALLBACK(+[](GtkWidget* widget, Host* h) {
    g_signal_handlers_disconnect_by_data(widget, h);
    fl_method_channel_set_method_call_handler(h->channel, nullptr, nullptr, nullptr);
    close_view(h, false);
    g_object_unref(h->channel);
    delete h;
  }), host);
#else
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));
  fl_method_channel_set_method_call_handler(channel, call, nullptr, nullptr);
  g_object_set_data_full(G_OBJECT(view), "capsule-channel", channel, g_object_unref);
#endif
}
