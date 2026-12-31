import 'package:flutter/services.dart' show Clipboard;

import '../connect/invite.dart';
import '../connect/pair_client.dart' show ConnectPairFailure;
import '../connect/pair_flow.dart';
import '../connect/qr_scanner.dart';
import '../command_lane.dart';
import '../action_roles.dart';
import '../l10n/localization.dart';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'package:lucide_flutter/lucide_flutter.dart';

import '../text_roles.dart';
import '../widgets.dart';

/// First screen of the native apps: where is your Unum server?
class ConnectPage extends StatefulWidget {
  const ConnectPage({
    required this.onConnect,
    this.onLocal,
    this.onPair,
    this.initialUrl,
    this.error,
    super.key,
  });

  final Future<void> Function(String url, bool Function() current) onConnect;
  final Future<void> Function()? onLocal;

  /// Only supply a real pairing flow. It owns navigation after approval.
  final PairFlow? onPair;
  final String? initialUrl;
  final String? error;

  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> with CommandLane {
  late final _url = TextEditingController(text: _safeAddress(widget.initialUrl));
  // A failed or cancelled handoff may already have consumed the relay slot.
  final _submittedRemote = <(String, String)>{};
  ConnectInvite? _invite;
  PairOperation? _operation;
  String? _deviceFingerprint;

  static String _safeAddress(String? value) =>
      value == null || value.toLowerCase().contains('unum://') ? '' : value;

  @override
  void didUpdateWidget(ConnectPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.onPair != widget.onPair) _cancelPair();
  }

  String? _pairError;
  late bool _addressOpen = widget.error != null;

  void _invalid() => setState(() => _pairError = context.l10n.pairPhoneInvalid);
  void _expired() => setState(() => _pairError = context.l10n.pairPhoneExpired);
  void _used() => setState(() => _pairError = context.l10n.pairPhoneUsed);

  void _review(ConnectInvite invite, {required bool scanned}) {
    if (!mounted || widget.onPair == null || _invite != null || (scanned && commandBusy)) return;
    // Even public fields in the QR are untrusted.
    final name = invite.serverName?.toLowerCase();
    if (invite.fingerprint == invite.secret ||
        (name != null && (name.contains('unum://') || name.contains(invite.inviteId))) ||
        [
          invite.serverName,
          invite.directUrl?.origin,
          invite.relayUrl?.origin,
        ].any((text) => text?.toLowerCase().contains(invite.secret.toLowerCase()) ?? false)) {
      _invalid();
      return;
    }
    if (invite.remote && _submittedRemote.contains((invite.serverId, invite.inviteId))) {
      _used();
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _error = null;
      _pairError = null;
      _invite = invite;
    });
    if (scanned && invite.canAutoRequest) _confirm(invite);
  }

  // Never put invitation data into an editable field, route or diagnostics.
  void _paste() {
    final revision = _revision;
    bool current() => mounted && revision == _revision && widget.onPair != null;
    runCommand(() async {
      try {
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        if (current()) _review(ConnectInvite.parse(data?.text?.trim() ?? ''), scanned: false);
      } on ConnectInviteExpired {
        if (current()) _expired();
      } catch (_) {
        if (current()) _invalid();
      }
    });
  }

  void _cancelPair() {
    _revision++;
    final operation = _operation;
    _operation = null;
    _deviceFingerprint = null;
    _invite = null;
    operation?.cancel();
  }

  Future<void> _confirm(ConnectInvite invite) async {
    final pair = widget.onPair;
    if (pair == null || _invite != invite || commandBusy || _operation != null) return;
    if (invite.expiresAt <= DateTime.now().millisecondsSinceEpoch ~/ 1000) {
      _invite = null;
      _expired();
      return;
    }
    if (invite.remote && !_submittedRemote.add((invite.serverId, invite.inviteId))) {
      _invite = null;
      _used();
      return;
    }
    final revision = ++_revision;
    bool current() => mounted && revision == _revision;
    try {
      final operation = pair(invite, pairEndpoint(invite), (fingerprint) {
        if (!current() || _deviceFingerprint != null) return;
        setState(() => _deviceFingerprint = fingerprint);
      });
      setState(() => _operation = operation);
      await operation.done;
    } catch (error) {
      if (mounted && current()) {
        _pairError = error == ConnectPairFailure.expired || error is ConnectInviteExpired
            ? context.l10n.pairPhoneExpired
            : context.l10n.pairPhoneFailure;
      }
    } finally {
      if (current()) {
        setState(() {
          _revision++;
          _operation = null;
          _deviceFingerprint = null;
          _invite = null;
        });
      }
    }
  }

  Widget _confirmation(AppLocalizations l, ConnectInvite invite) {
    void cancel() => setState(_cancelPair);

    final active = _operation != null;
    final digest = _deviceFingerprint;
    final name = invite.serverName;
    final (step, title, hint) = switch ((active, digest)) {
      (false, _) => (0, l.pairReview, l.pairPhoneReview),
      (true, null) => (1, l.pairConnecting, null),
      (true, _) => (2, l.pairWaiting, l.loginWaitHint),
    };
    final origin = (invite.remote ? invite.relayUrl : invite.directUrl)!.origin;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) cancel();
      },
      child: AuthScaffold(
        step: (step, 3),
        title: title,
        description: hint,
        fields: [
          if (name != null) AppText.dialogTitle(quotedSiteText(name)),
          // Always show the actual destination before an explicit request.
          if (!active) AppText.detail('${invite.remote ? l.pairRelay : l.authAddress}\n$origin'),
          if (!active && invite.remote && invite.directUrl != null)
            AppText.detail('${l.authAddress}\n${invite.directUrl!.origin}'),
          if (!active) ...[
            AppText.label(l.pairPermissions),
            AppText.detail(
              [
                if (invite.remote) l.connectRemote,
                if (invite.push) l.connectPush,
                if (!invite.remote && !invite.push) l.connectBasic,
              ].join(' · '),
            ),
          ],
          TRDisclosureButton(
            key: ValueKey(active),
            label: Text(l.pairPhoneDetails),
            content: TRFlowColumn.fields(
              children: [
                if (active) AppText.detail('${invite.remote ? l.pairRelay : l.authAddress}\n$origin'),
                AppText.detail('${l.pairServer}\n${invite.serverId}'),
                if (!invite.remote && invite.relayUrl != null)
                  AppText.detail('${l.pairRelay}\n${invite.relayUrl!.origin}'),
                if (active && invite.remote && invite.directUrl != null)
                  AppText.detail('${l.authAddress}\n${invite.directUrl!.origin}'),
                AppText.detail('${l.pairFingerprint}\n${invite.fingerprint}'),
                if (digest != null) AppText.detail('${l.pairDeviceFingerprint}\n$digest'),
              ],
            ),
          ),
        ],
        actions: [
          TRButton(appearance: AppAction.cancel, onPressed: cancel, child: Text(l.commonCancel)),
          if (!active)
            TRButton(
              intent: AppAction.commit,
              loading: commandBusy,
              onPressed: commandBusy ? null : () => _confirm(invite),
              child: Text(l.pairConfirm),
            ),
        ],
      ),
    );
  }

  late String? _error = widget.error;
  late bool _remote = widget.initialUrl?.trim().isNotEmpty ?? false;
  int _revision = 0;

  @override
  void dispose() {
    _cancelPair();
    _url.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (commandBusy || _invite != null) return;
    final input = _url.text.trim();
    final url = input.contains('://') ? input : 'https://$input';
    final uri = Uri.tryParse(url);
    if (input.isEmpty ||
        uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.port < 1 ||
        uri.port > 65535 ||
        input.contains('\\') ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        RegExp(r'\s').hasMatch(url)) {
      setState(() => _error = context.l10n.authInvalidAddress);
      return;
    }
    final revision = _revision;
    bool current() => mounted && revision == _revision;
    await runCommand(() async {
      try {
        await widget.onConnect(url, current);
      } catch (_) {
        if (current()) setState(() => _error = context.l10n.authRetryAddress);
      }
    }, onStart: () => _error = null);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    if (_invite case final invite?) return _confirmation(l, invite);
    final local = widget.onLocal;
    if (local != null && !_remote) {
      return AuthScaffold(
        title: l.desktopChoice,
        allowLanguageChange: true,
        fields: [
          if (widget.error case final message?) ErrorAlert(message),
          TRListCard(
            children: [
              TRNavigationRow(
                leading: const Icon(LucideIcons.monitor),
                label: AppText.paneTitle(l.desktopStart),
                description: AppText.support(l.onboardLocal),
                enabled: !commandBusy,
                onPressed: () => runCommand(local),
              ),
              TRNavigationRow(
                leading: const Icon(LucideIcons.link),
                label: AppText.paneTitle(l.connectExisting),
                description: AppText.support(l.onboardRemote),
                enabled: !commandBusy,
                onPressed: () {
                  if (commandBusy) return;
                  setState(() {
                    _remote = true;
                    _error = null;
                  });
                },
              ),
            ],
          ),
        ],
        actions: const [],
      );
    }
    void back() {
      if (commandBusy) return;
      setState(() {
        _remote = false;
        _revision++;
      });
    }

    final address = TRTextField(
      help: local == null
          ? TRDisclosureButton(label: Text(l.onboardHelp), content: AppText.detail(l.onboardHint))
          : null,
      label: l.authAddress,
      placeholder: 'https://unum.example.com',
      controller: _url,
      keyboardType: TextInputType.url,
      autofocus: widget.onPair == null,
      onChanged: (value) {
        if (_safeAddress(value) != value) {
          _url.clear();
          _revision++;
          setState(() => _error = l.authInvalidAddress);
          return;
        }
        _revision++;
        setState(() {
          _error = null;
          _pairError = null;
        });
      },
      errorText: _error,
      onEditingComplete: _url.clearComposing,
      onSubmitted: (_) => _submit(),
    );
    final connect = TRButton(
      intent: AppAction.commit,
      loading: commandBusy,
      onPressed: commandBusy || _url.text.trim().isEmpty ? null : _submit,
      child: Text(l.authConnect),
    );
    if (widget.onPair == null || local != null) {
      return PopScope(
        canPop: local == null,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && local != null) back();
        },
        child: AuthScaffold(
          title: l.authConnect,
          description: l.authAddressHint,
          allowLanguageChange: local == null,
          fields: [address],
          actions: [
            if (local != null)
              TRButton(
                appearance: AppAction.cancel,
                onPressed: commandBusy ? null : back,
                child: Text(l.commonBack),
              ),
            connect,
          ],
        ),
      );
    }
    return ConnectQrScanner(
      onInvite: (invite) => _review(invite, scanned: true),
      onExpired: _expired,
      onInvalid: _invalid,
      onPaste: _paste,
      errorLabel: l.pairCameraError,
      builder: (context, start, paste, preview, cancel) {
        final pasteButton = TRButton(
          appearance: AppAction.alternative,
          onPressed: commandBusy ? null : paste,
          leading: const Icon(LucideIcons.clipboard),
          child: Text(l.pairPaste),
        );
        if (preview == null) {
          return AuthScaffold(
            title: l.pairPhoneTitle,
            allowLanguageChange: true,
            step: (0, 3),
            description: start == null ? null : l.pairPhoneHint,
            fields: [
              if (_pairError case final message?) ErrorAlert(message),
              if (start != null)
                TRButton(
                  intent: AppAction.commit,
                  leading: const Icon(LucideIcons.qrCode),
                  onPressed: commandBusy
                      ? null
                      : () {
                          if (commandBusy || _invite != null) return;
                          FocusManager.instance.primaryFocus?.unfocus();
                          setState(() => _pairError = null);
                          start();
                        },
                  child: Text(l.pairScan),
                ),
              pasteButton,
              TRCollapsible(
                trigger: Text(l.pairPhoneAddress),
                open: _addressOpen,
                onOpenChange: (open) {
                  if (!open) FocusManager.instance.primaryFocus?.unfocus();
                  setState(() => _addressOpen = open);
                },
                disabled: commandBusy,
                content: TRFlowColumn.fields(children: [address, connect]),
              ),
            ],
            actions: const [],
          );
        }
        return PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) cancel?.call();
          },
          child: AuthScaffold(
            title: l.pairScan,
            step: (0, 3),
            description: l.pairPhoneHint,
            fields: [
              AspectRatio(aspectRatio: 1, child: preview),
              pasteButton,
            ],
            actions: [TRButton(appearance: AppAction.cancel, onPressed: cancel, child: Text(l.commonCancel))],
          ),
        );
      },
    );
  }
}
