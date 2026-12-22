part of 'request_card.dart';

const _capsuleActions = {
  'capsule_save',
  'capsule_create',
  'capsule_write',
  'capsule_edit',
  'capsule_delete_file',
  'capsule_capture',
  'capsule_preview',
  'capsule_list',
  'capsule_read',
  'capsule_info',
  'capsule_validate',
};

Map<String, String> _sources(Object? value) => {
  if (value is Map)
    for (final e in value.entries)
      if (e.value is String) e.key.toString(): e.value as String,
};

// Present input values separately from source. Never deserialize or execute guest text.
Iterable<String> _fields(Object? value, [String path = '']) sync* {
  if (value is Map) {
    for (final e in value.entries) {
      yield* _fields(e.value, path.isEmpty ? '${e.key}' : '$path › ${e.key}');
    }
  } else if (value is List) {
    for (final (i, item) in value.indexed) {
      yield* _fields(item, '$path ${i + 1}'.trim());
    }
  } else {
    yield path.isEmpty ? '$value' : '$path: $value';
  }
}

extension on _ApprovalCard {
  Widget _capsuleCard(BuildContext context, Map args) {
    final l = context.l10n;
    final tool = request.tool;
    final pending = state is RequestPending;
    final review = args['review'] is Map ? args['review'] as Map : const {};
    final before = _sources(review['before']);
    final after = _sources(review['after']);
    final comparison = review['comparison'] == true;
    // Older transcripts carry raw files instead of server-verified comparisons.
    if (review.isEmpty) {
      after.addAll(_sources(args['files']));
      if (args['code'] case final String code) after['view.js'] = code;
      if (args['modules'] case final Map modules) after.addAll(_sources(modules));
      if (tool == 'capsule_write' && args['path'] is String && args['content'] is String) {
        after[args['path'] as String] = args['content'] as String;
      }
    }
    final changed = {...before.keys, ...after.keys}.where((p) => before[p] != after[p]).toList();
    final save = tool == 'capsule_save';
    final create = tool == 'capsule_create' || save && args['revision'] == 0;
    final remove = tool == 'capsule_delete_file';
    final capture = tool == 'capsule_capture';
    final run = tool == 'runtime_run';
    final edit = save || tool == 'capsule_write' || tool == 'capsule_edit';
    final deleted = <String>{
      if (remove && args['path'] is String) args['path'] as String,
      if (save && args['deleted_files'] is List) ...(args['deleted_files'] as List).whereType<String>(),
      if (save) ...before.keys.where((p) => !after.containsKey(p)),
      if (save && args['changes'] is Map)
        for (final e in (args['changes'] as Map).entries)
          if (e.value == null) e.key.toString(),
    };
    final destructive = remove || deleted.isNotEmpty;
    final name = (review['title'] ?? args['title'] ?? args['capsule'] ?? l.commonCapsule).toString();
    final (question, verb) = switch (tool) {
      _ when create => (l.reviewCreate(name), l.environmentsCreate),
      _ when remove => (l.reviewDelete(name), l.commonDelete),
      _ when edit => (l.reviewUpdate(name), l.reviewDoEdit),
      _ when capture => (l.reviewCapture, l.reviewDoTest),
      _ when run => (l.reviewRun(name), l.reviewDoRun),
      'capsule_list' => (l.reviewList, l.requestAllow),
      'capsule_read' || 'capsule_info' => (l.reviewRead, l.requestAllow),
      _ => (l.reviewTest, l.reviewDoTest),
    };
    final hasFiles = before.isNotEmpty || after.isNotEmpty;
    final inspect = comparison ? l.reviewShowChanges : l.reviewShowCode;
    void open() => showCapsuleSourceReview(
      context,
      title: '$name · $inspect',
      before: before,
      after: after,
      comparison: comparison,
    );
    final icon = capture
        ? LucideIcons.camera
        : destructive
        ? LucideIcons.trash2
        : run
        ? LucideIcons.play
        : LucideIcons.box;
    if (!pending) {
      return Row(
        spacing: TRSpacing.small,
        children: [
          Expanded(
            child: TRChatRequestCard(
              icon: icon,
              title: '$name · $verb',
              resolvedLabel: _resolved(l, state, approvals: true),
              resolvedIcon: state is RequestApproved ? LucideIcons.check : LucideIcons.ban,
            ),
          ),
          if (hasFiles) TRLink(onTap: open, child: Text(inspect)),
        ],
      );
    }
    final script = args['script'] is Map ? args['script'] as Map : const {};
    final grants = <String>[];
    var sensitive = false;
    if (run) {
      for (final (key, label) in [('read', l.reviewReads), ('write', l.reviewWrites)]) {
        final files = script[key];
        if (files is List && files.isNotEmpty) grants.add('$label · ${files.join(', ')}');
      }
      if (script['fetch'] case final List scopes) {
        for (final scope in scopes.whereType<Map>()) {
          final methods = scope['methods'];
          final sends = methods is! List || methods.isEmpty || methods.any((v) => v != 'GET' && v != 'HEAD');
          final url = Uri.tryParse('${scope['url']}');
          final dest = url == null || url.host.isEmpty ? '${scope['url']}' : url.authority;
          grants.add('${sends ? l.reviewSend : l.reviewFetch} · $dest');
          if (scope['credential'] != null) grants.add(l.reviewVault);
          sensitive = true;
        }
      }
      if (script['calls'] case final List calls) {
        for (final call in calls.whereType<String>()) {
          grants.add('${l.reviewTool} · ${describeAction(call, null, messages: l).label}');
          sensitive = true;
        }
      }
    }
    final details = <String>[
      if (args['capsule'] != null) '${l.commonCapsule}: ${args['capsule']}',
      if (args['revision'] != null) '#${args['revision']}',
      if (args['tool'] != null) '${l.reviewTool}: ${args['tool']}',
      if (args['args'] != null) ..._fields(detailArguments(tool, args['args']), l.reviewParams),
      if (run)
        for (final key in ['fetch', 'calls'])
          if (script[key] != null) ..._fields(detailArguments(tool, script[key]), key),
      for (final key in [
        'actions',
        'requests',
        'steps',
        'viewports',
        'theme',
        'inputs',
        'storage',
        'responses',
        'tool_results',
      ])
        if (args[key] != null) ..._fields(args[key], key),
      if (review.isEmpty)
        for (final key in ['changes', 'edits', 'oldText', 'newText'])
          if (args[key] != null) ..._fields(args[key], key),
    ];
    final text = <String>[
      if (args['summary'] case final String summary when summary.trim().isNotEmpty) summary.trim(),
      if (capture) ...[
        if (args['capture_device'] case final String device) l.approvalCaptureDevice(device),
        l.approvalCapsuleCapture,
      ] else if (save && !create)
        l.approvalCapsuleSave
      else if (save && after.containsKey('public/app.js'))
        l.reviewNewBrowser
      else if (!create && (edit || remove))
        l.approvalCapsuleEdit,
      if (args['follow_up_edits'] == true) l.reviewChain,
    ];
    final subject = args['capsule'] ?? args['title'];
    final label = [
      l.commonCapsule,
      if (subject != null && (!create && !edit && !remove && !run || subject != name)) subject,
      if (args['path'] != null && !remove) args['path'],
    ].join(' · ');
    final body = <Widget>[
      if (deleted.isNotEmpty)
        TRText(
          '${l.reviewDeleted} · ${deleted.join(', ')}',
          color: TRTextColor.danger,
          variant: TRTextVariant.bodySm,
        ),
      for (final grant in grants.toSet()) TRText(grant, variant: TRTextVariant.bodySm),
      if (hasFiles)
        Wrap(
          spacing: TRSpacing.small,
          runSpacing: TRSpacing.small,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            TRText(
              comparison ? l.reviewChangedCount(changed.length) : l.reviewFileCount(after.length),
              variant: TRTextVariant.bodySm,
              color: TRTextColor.muted,
            ),
            TRLink(onTap: open, underline: TRLinkUnderline.always, child: Text(inspect)),
          ],
        ),
      if ((!hasFiles && (run || capture || edit || remove)) || (save && !create && !comparison))
        TRText(l.reviewNoSnapshot, variant: TRTextVariant.bodySm, color: TRTextColor.warning),
      if (details.isNotEmpty &&
          (capture || run || tool == 'dry_run' || tool == 'capsule_preview' || review.isEmpty && edit))
        TRDisclosureButton(
          label: Text(capture ? l.reviewSteps : l.reviewInputs),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: TRMeasurements.measureLg),
            child: SingleChildScrollView(
              child: TRText.selectable(details.join('\n'), variant: TRTextVariant.bodySm),
            ),
          ),
        ),
    ];
    return TRChatRequestCard(
      icon: icon,
      eyebrow: label,
      title: question,
      intent: destructive
          ? TRIntent.danger
          : capture || sensitive
          ? TRIntent.warning
          : TRIntent.primary,
      description: text.isEmpty ? null : text.join('\n'),
      body: body.isEmpty
          ? null
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              spacing: TRSpacing.small,
              children: body,
            ),
      secondaryActions: [
        TRButton(
          appearance: TRAppearance.ghost,
          onPressed: () => responder.deny(id),
          child: Text(l.commonCancel),
        ),
      ],
      actions: [
        TRButton(
          intent: destructive ? TRIntent.danger : TRIntent.primary,
          onPressed: () => responder.approve(id),
          child: Text(verb),
        ),
      ],
    );
  }
}
