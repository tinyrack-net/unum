import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../action_roles.dart';
import '../chat/model_picker.dart';
import '../core_client.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../widgets.dart';
import 'provider_form.dart';

enum ConnectionStage { pick, connect, model }

/// Pick a provider, authenticate, then choose a model only when there is no
/// default yet. Settings and first-run setup differ only in how they present
/// it and in [save].
class ConnectionFlow extends ChangeNotifier {
  ConnectionFlow({
    required this.api,
    required this.needsModel,
    required this.save,
    required this.unauthorized,
    this.setupCode,
  });
  final CoreApi api;
  final bool needsModel;
  final Future<void> Function(ConnectionDraft draft, String? name, String? model) save;
  final Future<void> Function() unauthorized;

  /// Authorizes the calls while the server is not configured yet.
  final String Function()? setupCode;

  ConnectionForm? form;
  LlmPreset? _preset;
  ConnectionDraft? draft;
  ConnectionIssue? issue;
  final name = TextEditingController(), model = TextEditingController();
  bool manual = false;
  String connectedTo = '';

  bool checking = false, saving = false, signingIn = false;
  bool get busy => checking || saving;

  /// The model list has to arrive before a model can be chosen.
  bool get unlisted => _choosing && draft?.listing == ModelListing.unreachable;
  bool _disposed = false;

  /// Leaving a step or cancelling discards every answer still on its way.
  int _generation = 0;

  ConnectionStage get stage => _choosing
      ? ConnectionStage.model
      : form == null
      ? ConnectionStage.pick
      : ConnectionStage.connect;
  bool _choosing = false;

  /// Switching to Custom suggests the preset's name.
  String get initialName => form?.switched ?? false ? form!.title : '';

  bool get dirty => stage == ConnectionStage.model || name.text != initialName || (form?.edited ?? false);

  void _replace(ConnectionForm? next) {
    final old = form;
    form = next;
    issue = null;
    draft = null;
    _choosing = false;
    signingIn = false;
    _generation++;
    // The fields of the old form are still mounted until the next frame.
    if (old != null) WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    notifyListeners();
  }

  void choose(LlmPreset preset) {
    if (busy) return;
    _preset = preset;
    name.clear();
    _replace(ConnectionForm.preset(preset));
  }

  void switchToCustom() {
    if (busy) return;
    name.text = form!.title;
    _replace(form!.toCustom());
  }

  /// A running check is cancelled in place, so typed input survives.
  void back() {
    if (saving) return;
    if (checking) {
      checking = false;
      _generation++;
      notifyListeners();
      return;
    }
    name.clear();
    _replace(
      stage == ConnectionStage.model && form != null || (form?.switched ?? false)
          ? ConnectionForm.preset(_preset!)
          : null,
    );
  }

  void changed() {
    issue = null;
    draft = null;
    notifyListeners();
  }

  Future<void> signIn() async {
    final current = form;
    if (busy || signingIn || current == null) return;
    signingIn = true;
    issue = null;
    notifyListeners();
    final generation = _generation;
    try {
      // Opening again reuses the pending sign-in. A browser that blocked the
      // first window allows it when nothing is awaited before.
      final url = current.signIn ?? await api.startAccount(current.presetId!, setupCode: setupCode?.call());
      if (generation != _generation) return;
      current.signIn = url;
      if (!await launchUrl(url, mode: LaunchMode.externalApplication, webOnlyWindowName: '_blank')) {
        if (generation == _generation) issue = ConnectionIssue(currentMessages.mcpCouldNotOpenTheSignInPage);
      }
    } on ApiException catch (e) {
      if (generation == _generation) await _failed(e);
    } on Exception {
      if (generation == _generation) {
        issue = ConnectionIssue(currentMessages.mcpCouldNotOpenTheSignInPage);
      }
    } finally {
      if (!_disposed && generation == _generation) {
        signingIn = false;
        notifyListeners();
      }
    }
  }

  /// Lists the models of a signed-in account again.
  Future<void> relist() async {
    if (busy || draft == null) return;
    await _check(DraftConnection(draft!.id), connectedTo);
  }

  Future<void> _failed(ApiException e) async {
    if (e.unauthorized && setupCode == null) return unauthorized();
    issue = connectionIssue(currentMessages, form, e);
    // A refused re-check discards the draft on the server as well.
    if (const {'draft_expired', 'key_rejected', 'sign_in_failed'}.contains(e.code)) _expire();
    if (_choosing) return;
    if (form?.kind == ConnectionKind.account) {
      // Sign-in results work once, whatever the outcome.
      form!.signIn = null;
      issue = ConnectionIssue(issue!.message, field: issue!.field);
    }
  }

  /// First-run setup with the endpoint and key of the server environment.
  Future<void> connectServer(String model) async {
    if (busy) return;
    this.model.text = model;
    await _check(const ServerConnection(), currentMessages.setupDefaults);
  }

  Future<void> connect() async {
    final current = form;
    if (busy || current == null) return;
    // Only the save failed: the verified draft is still waiting.
    if (draft != null) return _save();
    final LlmConnection connection;
    try {
      connection = current.connection(currentMessages);
    } on ConnectionIssue catch (e) {
      issue = e;
      current.focusIssue(e);
      notifyListeners();
      return;
    }
    if (current.kind == ConnectionKind.account) {
      // Codes work once. Cancelling this check needs a new sign-in too.
      current.callback.clear();
      current.signIn = null;
    }
    model.clear();
    final typed = name.text.trim();
    await _check(connection, typed.isEmpty ? current.title : typed);
  }

  Future<void> _check(LlmConnection connection, String label) async {
    final generation = ++_generation;
    bool current() => !_disposed && generation == _generation;
    checking = true;
    issue = null;
    notifyListeners();
    try {
      final result = await api.checkConnection(connection, setupCode: setupCode?.call());
      if (!current()) return;
      draft = result;
      connectedTo = label;
      form?.clearSecrets();
      form?.signIn = null;
    } on ApiException catch (e) {
      if (current()) await _failed(e);
    } on Exception {
      if (current()) issue = ConnectionIssue(currentMessages.errorResponse);
    } finally {
      if (current()) {
        checking = false;
        form?.focusIssue(issue);
        if (draft != null && needsModel) {
          _choosing = true;
          manual = draft!.listing == ModelListing.unsupported;
        }
        notifyListeners();
      }
    }
    if (current() && draft != null && !needsModel) await _save();
  }

  Future<void> finish() async {
    if (busy || draft == null) return;
    if (model.text.trim().isEmpty) {
      issue = ConnectionIssue(currentMessages.modelMissing, field: ConnectionField.model);
      notifyListeners();
      return;
    }
    await _save();
  }

  Future<void> _save() async {
    final pending = draft!;
    final typed = name.text.trim();
    saving = true;
    issue = null;
    notifyListeners();
    try {
      await save(pending, typed.isEmpty ? null : typed, needsModel ? model.text.trim() : null);
    } on ApiException catch (e) {
      if (_disposed) return;
      if (e.code == 'draft_expired') _expire();
      if (e.unauthorized && setupCode == null) {
        await unauthorized();
      } else {
        // A rejected name or model leaves the draft valid.
        issue = connectionIssue(currentMessages, null, e);
      }
    } on Exception {
      if (!_disposed) issue = ConnectionIssue(currentMessages.errorResponse);
    } finally {
      if (!_disposed) {
        saving = false;
        notifyListeners();
      }
    }
  }

  /// Single use and short-lived: only a new check can continue.
  void _expire() {
    draft = null;
    _choosing = false;
  }

  void setManual(bool value) {
    manual = value;
    model.clear();
    issue = null;
    notifyListeners();
  }

  void modelChanged() {
    issue = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    form?.dispose();
    name.dispose();
    model.dispose();
    super.dispose();
  }
}

String connectionTitle(AppLocalizations l, ConnectionFlow flow) => switch (flow.stage) {
  ConnectionStage.pick => l.providerAdd,
  ConnectionStage.connect => flow.form!.kind == ConnectionKind.custom ? l.providerCustom : flow.form!.title,
  ConnectionStage.model => l.providerDefault,
};

/// Every provider, searchable by name, with Custom last.
class ConnectionPicker extends StatefulWidget {
  const ConnectionPicker({required this.flow, required this.presets, this.serverModel, super.key});
  final ConnectionFlow flow;
  final List<LlmPreset> presets;

  /// Offers the connection from the server environment, with its model.
  final String? serverModel;

  @override
  State<ConnectionPicker> createState() => _ConnectionPickerState();
}

class _ConnectionPickerState extends State<ConnectionPicker> {
  final query = TextEditingController();

  @override
  void dispose() {
    query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final flow = widget.flow;
    final term = query.text.trim().toLowerCase();
    String label(LlmPreset p) => p.kind == ConnectionKind.custom ? l.providerCustom : p.name;
    final matches = [
      for (final p in widget.presets)
        if (label(p).toLowerCase().contains(term) || p.name.toLowerCase().contains(term)) p,
    ];
    final server = widget.serverModel != null && l.setupDefaults.toLowerCase().contains(term);
    final sections = [
      for (final (kind, title) in [
        (ConnectionKind.account, l.accountProviderTitle),
        (ConnectionKind.apiKey, l.modelKey),
        (ConnectionKind.local, l.providerLocalGroup),
        (ConnectionKind.custom, null),
      ])
        if (matches.where((p) => p.kind == kind).toList() case final group when group.isNotEmpty)
          (title, group),
    ];
    return TRFlowColumn.pageGroups(
      children: [
        TRTextField(
          key: const ValueKey('provider-search'),
          controller: query,
          enabled: !flow.busy,
          leadingIcon: LucideIcons.search,
          placeholder: l.providerSearch,
          textInputAction: TextInputAction.search,
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) {
            if (matches.length == 1 && !server) flow.choose(matches.single);
          },
          trailingAction: query.text.isEmpty
              ? null
              : TRFieldAction(
                  icon: LucideIcons.x,
                  label: l.filesClear,
                  onPressed: () => setState(query.clear),
                ),
        ),
        if (server)
          TRSettingsGroup(
            children: [
              TRNavigationRow(
                label: Text(l.setupDefaults),
                enabled: !flow.busy,
                trailing: flow.checking ? TRSpinner(label: l.demoLoading) : null,
                onPressed: flow.busy ? null : () => flow.connectServer(widget.serverModel!),
              ),
            ],
          ),
        if (flow.issue case final issue?) ConnectionIssueAlert(issue),
        for (final (title, group) in sections)
          () {
            final rows = TRSettingsGroup(
              children: [
                for (final p in group)
                  TRNavigationRow(
                    key: ValueKey('provider-${p.id}'),
                    label: Text(label(p)),
                    enabled: !flow.busy,
                    onPressed: flow.busy ? null : () => flow.choose(p),
                  ),
              ],
            );
            return title == null ? rows : Section(title: title, child: rows);
          }(),
        if (sections.isEmpty && !server)
          Semantics(liveRegion: true, child: AppText.support(l.providerNoMatch)),
      ],
    );
  }
}

/// The body of the current step after the picker.
class ConnectionStep extends StatelessWidget {
  const ConnectionStep({required this.flow, super.key});
  final ConnectionFlow flow;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final issue = flow.issue;
    if (flow.stage == ConnectionStage.connect) {
      final form = flow.form!;
      return ConnectionFields(
        form: form,
        name: form.kind == ConnectionKind.custom ? flow.name : null,
        busy: flow.busy,
        issue: issue,
        onChanged: flow.changed,
        onSubmit: flow.connect,
        onSignIn: flow.signIn,
        signingIn: flow.signingIn,
        onSwitch: form.kind == ConnectionKind.apiKey ? flow.switchToCustom : null,
      );
    }
    final draft = flow.draft!;
    final message = switch (draft.listing) {
      ModelListing.unsupported => l.providerNoList,
      ModelListing.unreachable => '${l.providerConnected(flow.connectedTo)}\n${l.modelFailed}',
      ModelListing.ok when draft.models.isEmpty => l.providerNoModels,
      ModelListing.ok => l.providerConnected(flow.connectedTo),
    };
    final wrong = issue?.field == ConnectionField.model ? issue!.message : null;
    return TRFlowColumn.fields(
      children: [
        Semantics(liveRegion: true, child: Text(message)),
        if (!flow.unlisted)
          TRSettingsForm(
            children: modelIdRows(
              context,
              id: flow.model,
              models: draft.models,
              manual: flow.manual,
              canList: draft.listing != ModelListing.unsupported,
              enabled: !flow.busy,
              errorText: wrong,
              onManual: flow.setManual,
              onChanged: flow.modelChanged,
              onSubmitted: flow.finish,
            ),
          ),
        if (issue != null && wrong == null) ConnectionIssueAlert(issue),
      ],
    );
  }
}

TRButton connectionAction(AppLocalizations l, ConnectionFlow flow, {String? finish}) {
  final choosing = flow.stage == ConnectionStage.model;
  return TRButton(
    intent: AppAction.commit,
    loading: flow.busy,
    onPressed: flow.busy
        ? null
        : (flow.unlisted
              ? flow.relist
              : choosing
              ? flow.finish
              : flow.connect),
    child: Text(
      flow.unlisted || (flow.issue?.retry ?? false)
          ? l.routerRetry
          : choosing
          ? finish ?? l.chatDone
          : l.requestConnect,
    ),
  );
}

/// Adds a connection from Settings: a dialog, or a page on phones.
Future<LlmProviders?> addConnection(
  BuildContext context, {
  required AppSession session,
  required LlmProviders catalog,
  void Function(ConnectionFlow flow)? onOpen,
}) => showTRViewer<LlmProviders>(
  context: context,
  builder: (_) => _AddConnection(session: session, catalog: catalog, page: true, onOpen: onOpen),
  wideBuilder: (_) => _AddConnection(session: session, catalog: catalog, page: false, onOpen: onOpen),
);

class _AddConnection extends StatefulWidget {
  const _AddConnection({
    required this.session,
    required this.catalog,
    required this.page,
    required this.onOpen,
  });
  final AppSession session;
  final LlmProviders catalog;
  final bool page;
  final void Function(ConnectionFlow flow)? onOpen;
  @override
  State<_AddConnection> createState() => _AddConnectionState();
}

class _AddConnectionState extends State<_AddConnection> {
  late final flow = ConnectionFlow(
    api: widget.session.api,
    needsModel: widget.catalog.defaultModel == null,
    unauthorized: widget.session.unauthorized,
    save: (draft, name, model) async {
      final result = await widget.session.api.saveConnection(draft.id, name: name, defaultModel: model);
      if (mounted) Navigator.pop(context, result);
    },
  );

  @override
  void initState() {
    super.initState();
    if (widget.onOpen case final open?) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) open(flow);
      });
    }
  }

  @override
  void dispose() {
    flow.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: flow,
    builder: (context, _) {
      final l = context.l10n;
      final title = connectionTitle(l, flow);
      if (flow.stage == ConnectionStage.pick) {
        final picker = ConnectionPicker(flow: flow, presets: widget.catalog.presets);
        if (widget.page) {
          return SettingsPage(
            pattern: const Information(),
            heading: SettingsHeading.secondary(title, readingColumn: true),
            leading: TRIconButton(
              label: l.commonBack,
              icon: const Icon(LucideIcons.arrowLeft),
              appearance: AppAction.auxiliary,
              onPressed: () => Navigator.maybePop(context),
            ),
            children: [picker],
          );
        }
        return TRDialog(
          title: Text(title),
          content: picker,
          actions: TRButton(
            appearance: AppAction.alternative,
            onPressed: () => Navigator.maybePop(context),
            child: Text(l.commonCancel),
          ),
        );
      }
      final form = flow.form;
      return AppEditor(
        key: ValueKey((flow.stage, form)),
        title: Text(title),
        busy: flow.saving,
        onBack: flow.back,
        // Going back while a check runs only cancels the check.
        changed:
            !flow.checking &&
            (flow.stage == ConnectionStage.model ||
                (form?.options.lookupChanged ?? false) ||
                (form?.headers.isNotEmpty ?? false)),
        fields: flow.checking || form == null ? const {} : {flow.name: flow.initialName, ...form.fields},
        content: ConnectionStep(flow: flow),
        primaryAction: connectionAction(l, flow),
      );
    },
  );
}
