part of '../core_client.dart';

class CapsuleVersion {
  const CapsuleVersion(this.revision, this.title);
  final int revision;
  final String title;
  factory CapsuleVersion.fromJson(Object? value) => switch (value) {
    {'revision': int revision, 'title': String title} => CapsuleVersion(revision, title),
    _ => throw const FormatException('Invalid capsule version'),
  };
}

class CapsuleSource extends CapsuleVersion {
  const CapsuleSource(
    this.id,
    super.revision,
    super.title,
    this.code,
    this.files, {
    this.description = '',
    this.icon = '',
    this.color = '',
  });
  final String description, icon, color;
  final String id;
  final String? code;
  final Map<String, String> files;
  factory CapsuleSource.fromJson(Object? value) {
    if (value case {'id': String id, 'revision': int revision, 'title': String title}) {
      final code = value['code'];
      final files = value['files'];
      if ((code is String && files == null) ||
          (files is Map &&
              code == null &&
              (files['server.js'] is String ||
                  files['capsule.json'] is String ||
                  files['script.json'] is String))) {
        return CapsuleSource(
          id,
          revision,
          title,
          code as String?,
          files is Map ? Map<String, String>.unmodifiable(files.cast<String, String>()) : const {},
          description: value['description'] as String? ?? '',
          icon: value['icon'] as String? ?? '',
          color: value['color'] as String? ?? '',
        );
      }
    }
    throw const FormatException('Invalid capsule source');
  }
  // Explicit allowlist: never export identity, permissions or runtime data.
  String exportJson() => jsonEncode({
    'format': 'unum-capsule-v1',
    'title': title,
    if (description.isNotEmpty) 'description': description,
    if (icon.isNotEmpty) 'icon': icon,
    if (color.isNotEmpty) 'color': color,
    if (code != null) 'code': code else 'files': files,
  });
}

class CapsulePage {
  const CapsulePage(this.items, [this.nextCursor]);
  final List<CapsuleSummary> items;
  final String? nextCursor;

  factory CapsulePage.fromJson(Object? data) {
    if (data is! Map) throw const FormatException('Invalid capsule page');
    final rows = data['items'];
    final cursor = data['next_cursor'];
    if (rows is! List || (cursor != null && cursor is! String)) {
      throw const FormatException('Invalid capsule page');
    }
    final byId = <String, CapsuleSummary>{};
    for (final value in rows) {
      final item = CapsuleSummary.fromJson(value);
      byId[item.id] = item;
    }
    return CapsulePage(byId.values.toList(), cursor as String?);
  }
}

/// Keep the complete declaration for review. Unknown actions must not be
/// silently omitted from a consent prompt.
class RefreshBlocker {
  RefreshBlocker._(this.type, this.action, this.message, this.button, this.onResolved, this.timeoutMs);
  final String type, action;
  final String? message, button, onResolved;
  final int? timeoutMs;

  factory RefreshBlocker.fromJson(Object? value) {
    if (value case {'type': String type, 'action': String action}
        when (type == 'modal' || type == 'loading') &&
            (action == 'dismiss' || action == 'wait') &&
            (value['onResolved'] == null || value['onResolved'] == 'report_error') &&
            value['message'] is String? &&
            value['button'] is String? &&
            value['timeoutMs'] is int?) {
      return RefreshBlocker._(
        type,
        action,
        value['message'] as String?,
        value['button'] as String?,
        value['onResolved'] as String?,
        value['timeoutMs'] as int?,
      );
    }
    throw const FormatException('Invalid refresh blocker');
  }

  Map<String, Object?> toJson() => {
    'type': type,
    'action': action,
    if (message != null) 'message': message,
    if (button != null) 'button': button,
    if (onResolved != null) 'onResolved': onResolved,
    if (timeoutMs != null) 'timeoutMs': timeoutMs,
  };
}

/// What a capsule declares it needs to refresh itself. Never a grant.
class RefreshRequest {
  const RefreshRequest({
    required this.tool,
    this.calls = const [],
    this.fetch = const [],
    this.sends = const [],
    this.profile,
    this.profileName,
    this.origins = const [],
    this.blockers = const [],
    this.minInterval = Duration.zero,
  });
  final String tool;

  /// Browser profile ID. Null without browser access.
  final String? profile;

  /// The profile's current name, for display only.
  final String? profileName;
  final List<String> calls, fetch, origins;
  final List<RefreshBlocker> blockers;

  /// False once the profile was deleted. The server then refuses any grant.
  bool get available => profile == null || profileName != null;

  /// The [fetch] addresses that may also receive data.
  final List<String> sends;
  final Duration minInterval;

  /// Every site the run can reach, for consent and the sign-in fallback.
  List<String> get sites => {...origins, ...fetch}.toList();

  /// Identifies the reviewed declaration, not a capsule revision.
  String get fingerprint =>
      jsonEncode([tool, calls, fetch, sends, profile, origins, if (blockers.isNotEmpty) blockers]);

  static List<String> _strings(Object? value) => switch (value) {
    null => const [],
    final List items when items.every((item) => item is String) => items.cast<String>(),
    _ => throw const FormatException('Invalid capsule refresh request'),
  };

  // Mirrors runtime::Grant. Without methods every method is allowed.
  static List<(String, bool)> _scopes(Object? value) => [
    if (value is List)
      for (final item in value)
        switch (item) {
          {'url': String url} => (
            url,
            switch (_strings(item['methods'])) {
              [] => true,
              final methods => methods.any((m) => m != 'GET' && m != 'HEAD'),
            },
          ),
          _ => throw const FormatException('Invalid capsule refresh request'),
        },
  ];

  factory RefreshRequest.fromJson(Object? json) => switch (json) {
    {'tool': String tool} => RefreshRequest(
      tool: tool,
      calls: _strings(json['calls']),
      fetch: [for (final scope in _scopes(json['fetch'])) scope.$1],
      sends: [
        for (final (url, sends) in _scopes(json['fetch']))
          if (sends) url,
      ],
      profile: json['profile'] as String?,
      profileName: json['profile_name'] as String?,
      origins: _strings(json['origins']),
      blockers: switch (json['blockers']) {
        null => const [],
        final List items => items.map(RefreshBlocker.fromJson).toList(growable: false),
        _ => throw const FormatException('Invalid refresh blockers'),
      },
      minInterval: Duration(seconds: json['min_interval_seconds'] as int? ?? 0),
    ),
    _ => throw const FormatException('Invalid capsule refresh request'),
  };
}

enum RefreshState {
  idle('idle'),
  running('running'),
  succeeded('succeeded'),
  failed('failed'),
  loginRequired('login_required'),
  needsAttention('needs_attention'),
  cancelled('cancelled');

  const RefreshState(this.wire);
  final String wire;
}

class RefreshStatus {
  const RefreshStatus(
    this.state, {
    this.run,
    this.startedAt,
    this.finishedAt,
    this.lastSuccessAt,
    this.message,
    this.loginUrl,
  });
  final RefreshState state;
  final String? run, message, loginUrl;
  final int? startedAt, finishedAt, lastSuccessAt;
  bool get running => state == RefreshState.running;

  factory RefreshStatus.fromJson(Object? json) {
    if (json case {'state': String name}) {
      final state = RefreshState.values.where((s) => s.wire == name).firstOrNull;
      if (state != null) {
        return RefreshStatus(
          state,
          run: json['run'] as String?,
          startedAt: json['started_at'] as int?,
          finishedAt: json['finished_at'] as int?,
          lastSuccessAt: json['last_success_at'] as int?,
          message: json['message'] as String?,
          loginUrl: json['login_url'] as String?,
        );
      }
    }
    throw const FormatException('Invalid capsule refresh status');
  }
}

class CapsuleSummary {
  const CapsuleSummary(
    this.id,
    this.title,
    this.revision, {
    this.description = '',
    this.icon = '',
    this.color = '',
    this.browser = false,
    this.runAllowed = true,
    this.hasBrowser = false,
    this.hasView = false,
    this.hasHistory = false,
    this.tools = const [],
    this.internet = false,
    this.personalData = false,
    this.refresh = false,
    this.refreshRequest,
  });

  /// Effective policy decision. [refreshRequest] is only the capsule's declaration.
  final bool refresh;
  final RefreshRequest? refreshRequest;
  bool get canRefresh => hasView && runAllowed && refresh;
  final String description, icon, color;
  final List<String> tools;
  final bool personalData, internet, browser, hasBrowser, hasView, hasHistory;
  final bool runAllowed;
  bool get canRunBrowser => hasView && runAllowed && hasBrowser && browser;
  final String id, title;
  final int revision;
  factory CapsuleSummary.fromJson(Object? json) => switch (json) {
    {'id': String id, 'title': String title, 'revision': int revision} => CapsuleSummary(
      id,
      title,
      revision,
      description: json['description'] as String? ?? '',
      icon: json['icon'] as String? ?? '',
      color: json['color'] as String? ?? '',
      browser: json['browser'] == true,
      runAllowed: json['run_allowed'] as bool? ?? true,
      hasView: json['has_view'] == true,
      hasHistory: json['has_history'] == true,
      tools: switch (json['tools']) {
        null => const [],
        final List items when items.every((item) => item is String) => items.cast<String>(),
        _ => throw const FormatException('Invalid capsule tools'),
      },
      hasBrowser: json['has_browser'] == true,
      internet: json['internet'] == true,
      personalData: json['personal_data'] == true,
      refresh: json['refresh'] == true,
      refreshRequest: switch (json['refresh_request']) {
        null => null,
        final value => RefreshRequest.fromJson(value),
      },
    ),
    _ => throw const FormatException('Invalid capsule summary'),
  };
}

class CapsuleBundle {
  const CapsuleBundle(this.revision, this.html, this.css, this.js, [this.assets = const {}]);
  final Map<String, String> assets;
  final int revision;
  final String html, css, js;
  factory CapsuleBundle.fromJson(Object? json) => switch (json) {
    {'revision': int revision, 'html': String html, 'css': String css, 'js': String js} => CapsuleBundle(
      revision,
      html,
      css,
      js,
      ((json as Map)['assets'] as Map?)?.cast<String, String>() ?? const {},
    ),
    _ => throw const FormatException('Invalid capsule bundle'),
  };
}

/// Owner API sends data, not a navigable URL or caller-provided HTTP headers.
class CapsuleRequest {
  const CapsuleRequest({required this.method, required this.path, this.body, this.contentType});
  final String method, path;
  final String? body, contentType;
  Map<String, dynamic> toJson() => {
    'method': method,
    'path': path,
    if (body != null) 'body': body,
    if (contentType != null) 'content_type': contentType,
  };
}

class CapsuleResponse {
  const CapsuleResponse(this.status, this.body, this.contentType);
  final int status;
  final String body, contentType;
  factory CapsuleResponse.fromJson(Object? json) => switch (json) {
    {'status': int status, 'body': String body, 'content_type': String type} => CapsuleResponse(
      status,
      body,
      type,
    ),
    _ => throw const FormatException('Invalid capsule response'),
  };
}

class CapsuleHttpOutput {
  const CapsuleHttpOutput(this.revision, this.response, {this.stream});
  final String? stream;
  final int revision;
  final CapsuleResponse response;
  static String? _streamId(Object? value) {
    if (value == null) return null;
    if (value is String && RegExp(r'^[\da-fA-F]{8}(-[\da-fA-F]{4}){3}-[\da-fA-F]{12}$').hasMatch(value)) {
      return value;
    }
    throw const FormatException('Invalid capsule stream ID');
  }

  factory CapsuleHttpOutput.fromJson(Object? json) => switch (json) {
    {'revision': int revision, 'response': final response} => CapsuleHttpOutput(
      revision,
      CapsuleResponse.fromJson(response),
      stream: _streamId(json['stream']),
    ),
    _ => throw const FormatException('Invalid capsule HTTP result'),
  };
}

class CapsuleView {
  const CapsuleView(this.revision, this.html);
  final int revision;
  final String html;
  factory CapsuleView.fromJson(Object? json) => switch (json) {
    {'revision': int revision, 'html': String html} => CapsuleView(revision, html),
    _ => throw const FormatException('Invalid capsule view'),
  };
}
