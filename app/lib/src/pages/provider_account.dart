import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../action_roles.dart';
import '../command_lane.dart';
import '../core_client.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../widgets.dart';

class ProviderAccountEditor extends StatefulWidget {
  const ProviderAccountEditor({
    required this.session,
    required this.vendor,
    required this.canRemove,
    this.saved,
    super.key,
  });
  final AppSession session;
  final String vendor;
  final LlmProviderView? saved;
  final bool canRemove;
  @override
  State<ProviderAccountEditor> createState() => _ProviderAccountState();
}

enum _AccountAction { start, open, save, remove }

class _ProviderAccountState extends State<ProviderAccountEditor> with CommandLane {
  String get brand => widget.vendor == 'codex' ? 'OpenAI Codex' : 'Claude';
  late final name = TextEditingController(text: widget.saved?.name ?? brand);
  late final model = TextEditingController(text: widget.saved?.model);
  final callback = TextEditingController();
  Uri? login;
  String? error;
  CoreApi get api => widget.session.api;
  @override
  void dispose() {
    name.dispose();
    model.dispose();
    callback.dispose();
    super.dispose();
  }

  _AccountAction? _active;
  Future<void> perform(
    _AccountAction action,
    Future<void> Function() task, {
    Future<bool> Function()? confirm,
  }) => runCommand(
    () async {
      try {
        await task();
      } on ApiException catch (e) {
        if (e.unauthorized) {
          await widget.session.unauthorized();
        } else if (mounted) {
          setState(() => error = context.l10n.accountProviderError);
        }
      } on Exception {
        if (mounted) setState(() => error = context.l10n.accountProviderError);
      }
    },
    confirm: confirm,
    onStart: () {
      error = null;
      _active = action;
    },
    onFinish: () => _active = null,
  );

  Future<void> start() => perform(_AccountAction.start, () async {
    callback.clear();
    login = null;
    final url = await api.startProviderAccount(widget.vendor);
    if (!mounted) return;
    setState(() => login = url);
  });
  Future<void> open() => perform(_AccountAction.open, () async {
    if (!await launchUrl(login!, mode: LaunchMode.externalApplication, webOnlyWindowName: '_blank') &&
        mounted) {
      setState(() => error = context.l10n.mcpCouldNotOpenTheSignInPage);
    }
  });
  Future<void> save() => perform(_AccountAction.save, () async {
    if (name.text.trim().isEmpty ||
        model.text.trim().isEmpty ||
        (login != null && callback.text.trim().isEmpty)) {
      setState(() => error = context.l10n.providerRequired);
      return;
    }
    final response = login == null ? null : callback.text.trim();
    callback.clear();
    login = null;
    final result = await api.saveProviderAccount(
      widget.vendor,
      id: widget.saved?.id,
      name: name.text.trim(),
      model: model.text.trim(),
      callback: response,
    );
    if (mounted) Navigator.pop(context, result);
  });
  Future<void> remove() => perform(
    _AccountAction.remove,
    () async {
      final result = await api.deleteProvider(widget.saved!.id);
      if (mounted) Navigator.pop(context, result);
    },
    confirm: () => confirmSettingsDanger(
      context,
      title: context.l10n.mcpRemovePrompt(widget.saved!.name),
      action: context.l10n.commonRemove,
      description: context.l10n.providerRemoveHint,
    ),
  );
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final initial = login == null && widget.saved == null;
    return AppEditor(
      title: Text(brand),
      busy: commandBusy,
      fields: {name: widget.saved?.name ?? brand, model: widget.saved?.model ?? '', callback: ''},
      content: TRFlowColumn.pageGroups(
        children: [
          AppText.support(l.accountProviderNotice),
          Section.list(
            title: l.mcpConnection,
            children: [
              TRTextField(inlineValue: true, controller: name, label: l.providerName),
              TRTextField(controller: model, label: l.modelIdentifier),
            ],
          ),
          if (login != null || widget.saved != null)
            Section.list(
              title: l.providerAuth,
              children: [
                if (login != null) ...[
                  TRNavigationRow(
                    disclosure: false,
                    enabled: !commandBusy,
                    trailing: _active == _AccountAction.open ? TRSpinner(label: l.demoLoading) : null,
                    onPressed: commandBusy ? null : open,
                    label: Text(l.authSignInTitle(brand)),
                  ),
                  TRTextField(
                    controller: callback,
                    label: l.accountProviderCallback,
                    obscureText: true,
                    maxLines: 1,
                  ),
                ] else if (widget.saved != null)
                  TRNavigationRow(
                    disclosure: false,
                    enabled: !commandBusy,
                    trailing: _active == _AccountAction.start ? TRSpinner(label: l.demoLoading) : null,
                    onPressed: commandBusy ? null : start,
                    label: Text(l.mcpSignInAgain),
                  ),
              ],
            ),
          if (login != null)
            AppText.support(
              widget.vendor == 'codex' ? l.accountProviderCodexHint : l.accountProviderClaudeHint,
            ),
          if (widget.canRemove)
            TRButton(
              intent: AppAction.destructive,
              appearance: AppAction.editorRemoval,
              loading: _active == _AccountAction.remove,
              onPressed: commandBusy ? null : remove,
              child: Text(l.commonRemove),
            ),
          if (error != null) ErrorAlert(error!),
        ],
      ),
      primaryAction: TRButton(
        intent: AppAction.commit,
        loading: _active == (initial ? _AccountAction.start : _AccountAction.save),
        onPressed: commandBusy
            ? null
            : initial
            ? start
            : save,
        child: Text(
          initial
              ? l.authSignIn
              : login != null
              ? l.requestConnect
              : l.settingsSaveChanges,
        ),
      ),
    );
  }
}
