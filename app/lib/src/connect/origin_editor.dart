import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../pages/settings_page.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import 'invite.dart' show parseConnectOrigin;

class ConnectOriginEditor extends StatefulWidget {
  const ConnectOriginEditor({super.key, required this.session, required this.reviewed});
  final AppSession session;
  final ConnectServiceSettings? reviewed;

  @override
  State<ConnectOriginEditor> createState() => _ConnectOriginEditorState();
}

class _ConnectOriginEditorState extends State<ConnectOriginEditor> with SettingsEditorController {
  late final api = widget.session.api;
  late ConnectServiceSettings? current = widget.reviewed;
  late final address = TextEditingController(text: current?.origin);
  bool uncertain = false;
  @override
  bool saving = false;

  String? get next {
    try {
      return parseConnectOrigin(address.text.trim()).origin;
    } on FormatException {
      return null;
    }
  }

  @override
  bool get dirty => current?.origin != null && next != parseConnectOrigin(current!.origin).origin;

  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.connectOrigin);
  }

  @override
  void dispose() {
    address.dispose();
    super.dispose();
  }

  Future<void> refresh() async {
    if (saving || !uncertain) return;
    setState(() => saving = true);
    try {
      final snapshot = await api.connectSettings();
      current = snapshot;
      uncertain = false;
    } catch (_) {
      // Keep the draft locked until a fresh revision is available.
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Future<void> save() async {
    final reviewed = current;
    final target = next;
    if (saving || uncertain || reviewed == null || !reviewed.canChangeOrigin || target == null || !dirty) {
      return;
    }
    final l = context.l10n;
    setState(() => saving = true);
    try {
      final confirmed = await confirmSettingsDanger(
        context,
        title: l.connectProviderConfirm,
        action: l.connectProviderChange,
        description:
            '${l.connectProviderCurrent}\n${reviewed.origin}\n\n${l.connectProviderNew}\n$target\n\n${l.connectProviderWarning}',
      );
      if (!mounted || !confirmed || next != target || !identical(api, widget.session.api)) return;
      await api.changeConnectOrigin(reviewed, target);
      if (!mounted) return;
      releaseDraft();
      context.pop();
    } catch (_) {
      uncertain = true;
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final snapshot = current;
    final direct = api.config.connectClient == null;
    final editable = direct && snapshot != null && snapshot.canChangeOrigin;
    final edit = Editing(
      label: l.commonSave,
      dirty: dirty,
      valid: editable && next != null && !uncertain,
      busy: saving,
      save: save,
    );
    return SettingsPage(
      leading: const SettingsUp(),
      heading: SettingsHeading.secondary(l.connectProvider, readingColumn: true),
      pattern: edit,
      error: uncertain ? l.connectUncertain : null,
      retry: uncertain ? refresh : null,
      children: [
        if (!editable)
          SettingsEmptyState(direct ? l.connectUnavailable : l.connectDirect)
        else ...[
          TRSettingsForm(
            children: [
              TRTextField(
                controller: address,
                label: l.connectProviderAddress,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.done,
                placeholder: snapshot.defaultOrigin,
                errorText: next == null ? l.connectProviderInvalid : null,
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => edit.onSave?.call(),
              ),
              TRNavigationRow(
                label: Text(l.promptRestore),
                description: Text(snapshot.defaultOrigin!, textDirection: TextDirection.ltr),
                disclosure: false,
                onPressed: address.text == snapshot.defaultOrigin
                    ? null
                    : () => setState(() => address.text = snapshot.defaultOrigin!),
              ),
            ],
          ),
          AppText.support(l.connectProviderHelp),
        ],
      ],
    );
  }
}
