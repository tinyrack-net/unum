import 'package:intl/intl.dart' show DateFormat;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../settings_framework.dart';

class SessionDetail extends StatefulWidget {
  const SessionDetail({super.key, required this.session, required this.device, required this.revoke});

  final AppSession session;
  final SessionInfo device;
  final Future<bool> Function() revoke;

  @override
  State<SessionDetail> createState() => _SessionDetailState();
}

class _SessionDetailState extends State<SessionDetail> with SettingsEditorController {
  late final _name = TextEditingController(text: widget.device.name);
  String? _error;
  bool _revoking = false;
  @override
  bool saving = false;
  @override
  bool get dirty => _name.text.trim() != widget.device.name;
  bool get _valid =>
      _name.text.trim().isNotEmpty &&
      _name.text.trim().runes.length <= 80 &&
      !RegExp(r'[\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]').hasMatch(_name.text);

  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.account);
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _exit() async {
    if (await confirmExit() && mounted && ModalRoute.isCurrentOf(context) == true) Navigator.pop(context);
  }

  Future<void> _submit({bool revoke = false}) async {
    if (saving || ModalRoute.isCurrentOf(context) != true) return;
    if (revoke ? dirty || widget.device.current : !dirty || !_valid) return;
    setState(() {
      saving = true;
      _revoking = revoke;
      _error = null;
    });
    try {
      if (revoke) {
        if (!await widget.revoke()) return;
      } else {
        await widget.session.api.renameSession(widget.device.id, _name.text.trim());
      }
      if (mounted) Navigator.pop(context, !revoke);
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else {
        _error = e.message;
      }
    } on Exception {
      if (mounted) _error = context.l10n.errorResponse;
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final device = widget.device;
    final date = DateFormat.yMMMd(Localizations.localeOf(context).toString()).add_jm();
    final edit = Editing(
      label: l.linkRename,
      save: _submit,
      dirty: dirty,
      valid: _valid,
      busy: saving,
      showSaveProgress: !_revoking,
    );
    return PopScope<bool>(
      canPop: !dirty && !saving,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _exit();
      },
      child: TRSurface.page(
        child: SafeArea(
          child: SettingsPage(
            leading: TRIconButton(
              appearance: AppAction.auxiliary,
              label: l.commonBack,
              icon: const Icon(LucideIcons.arrowLeft),
              onPressed: saving ? null : _exit,
            ),
            heading: SettingsHeading.secondary(
              device.current ? '${device.name} · ${l.settingsThisDevice}' : device.name,
              readingColumn: true,
            ),
            pattern: edit,
            error: _error,
            children: [
              TRTextField(
                label: l.linkDeviceName,
                controller: _name,
                enabled: !saving,
                errorText: _valid ? null : l.linkInvalidName,
                onChanged: (_) => setState(() => _error = null),
                onSubmitted: (_) => edit.onSave?.call(),
              ),
              TRSettingsGroup(
                children: [
                  TRNavigationRow.staticContent(
                    label: Text(l.linkLastSeen),
                    description: Text(date.format(device.lastSeen)),
                  ),
                  TRNavigationRow.staticContent(
                    label: Text(l.linkRegistered),
                    description: Text(date.format(device.createdAt)),
                  ),
                ],
              ),
              if (!device.current)
                TRSettingsGroup(
                  children: [
                    settingsDangerRow(
                      label: l.settingsRevoke,
                      busy: saving,
                      dirty: dirty,
                      onPressed: () => _submit(revoke: true),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}
