import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../text_roles.dart';
import '../widgets.dart';
import 'qr.dart';

/// The caller checks remote login availability. The server authorizes each
/// operation for the signed-in account, including non-administrators.
Future<void> showLoginInvite(BuildContext context, CoreApi api, AccountInfo account) async {
  if (api.config.connectClient != null || account.status != AccountStatus.active) return;
  await showTREditor<bool>(context: context, builder: (_) => _Invite(api, account));
}

class _Invite extends StatefulWidget {
  const _Invite(this.api, this.account);
  final CoreApi api;
  final AccountInfo account;
  @override
  State<_Invite> createState() => _InviteState();
}

class _InviteState extends State<_Invite> {
  bool busy = false, failed = false, reading = false, approved = false, ended = false;
  bool approving = false;
  final _cancellations = <String>{};

  // Route removal and late issuance bypass normal dialog cancellation. Do not
  // repeat an uncertain DELETE or race an approval already sent to the server.
  Future<void> _abandon(CoreApi api, IssuedConnectInvite? item) async {
    if (item == null || approved || approving || ended || !_cancellations.add(item.id)) return;
    try {
      await api.cancelConnectInvite(item.id);
    } catch (_) {
      // Server-side expiration is the fallback if the connection was lost.
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ModalRoute.isCurrentOf(context) == true) issue();
    });
  }

  IssuedConnectInvite? invite;
  ConnectInviteStatus? claim;
  Timer? timer;
  int get left => (invite?.expiresAt ?? 0) - DateTime.now().millisecondsSinceEpoch ~/ 1000;
  @override
  void dispose() {
    timer?.cancel();
    unawaited(_abandon(widget.api, invite));
    super.dispose();
  }

  Future<bool> write(Future<void> Function() action) async {
    if (busy) return false;
    setState(() {
      busy = true;
      failed = false;
    });
    try {
      await action();
      return true;
    } catch (_) {
      failed = true;
      return false;
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void issue() => write(() async {
    if (invite != null) return;
    if (!mounted || ModalRoute.isCurrentOf(context) != true) return;
    final api = widget.api;
    invite = await api.issueConnectInvite(push: false, remote: true, includeServerName: true);
    if (!mounted) return _abandon(api, invite);
    timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (left <= 0 || ended) t.cancel();
      setState(() {});
      if (t.isActive && t.tick.isEven) poll();
    });
  });
  Future<void> poll() async {
    if (reading || busy || failed || ended || left <= 0) return;
    reading = true;
    final issued = invite!;
    try {
      final status = await widget.api.connectInviteStatus(issued.id);
      if (!mounted || busy || failed || issued != invite || ended || left <= 0) return;
      if (status.id != issued.id ||
          status.expiresAt != issued.expiresAt ||
          // A consumed claim must never switch to a different device.
          (claim?.fingerprint != null &&
              (claim!.fingerprint != status.fingerprint || claim!.name != status.name)) ||
          status.push ||
          !status.remote ||
          (status.name == null) != (status.fingerprint == null) ||
          (status.fingerprint != null && !ConnectInvite.validDeviceFingerprint(status.fingerprint!)) ||
          (status.name != null && status.name!.trim().isEmpty)) {
        claim = null;
        failed = true;
        return;
      }
      approved |= status.approved;
      claim = status;
    } catch (e) {
      if (!mounted || busy || issued != invite) return;
      if (e is ApiException && e.status == 404) {
        ended = true;
        if (approved && ModalRoute.isCurrentOf(context) == true) Navigator.pop(context, true);
      } else {
        failed = true;
      }
    } finally {
      reading = false;
      if (mounted) setState(() {});
    }
  }

  void approve(ConnectInviteStatus reviewed) {
    if (failed ||
        reviewed.fingerprint == null ||
        reviewed.id != invite?.id ||
        approved ||
        ended ||
        left <= 0 ||
        ModalRoute.isCurrentOf(context) != true ||
        reviewed.fingerprint != claim?.fingerprint) {
      return;
    }
    write(() async {
      if (!mounted || left <= 0 || ModalRoute.isCurrentOf(context) != true) return;
      approving = true;
      await widget.api.approveConnectInvite(reviewed.id, fingerprint: reviewed.fingerprint!);
      approved = true;
    });
  }

  Future<bool> cancel() async {
    if (busy) return false;
    if (invite == null || ended || left <= 0 || approved) return true;
    if (!_cancellations.add(invite!.id)) return true;
    final cancelled = await write(() async {
      try {
        await widget.api.cancelConnectInvite(invite!.id);
      } on ApiException catch (e) {
        if (e.status != 404) rethrow;
      }
      ended = true;
    });
    // TREditor checks the rebuilt busy flag before allowing dismissal.
    if (cancelled && mounted) await WidgetsBinding.instance.endOfFrame;
    return cancelled;
  }

  Future<void> renew() async {
    if (busy || approved || !await cancel() || !mounted || ModalRoute.isCurrentOf(context) != true) return;
    timer?.cancel();
    setState(() {
      invite = null;
      claim = null;
      approving = false;
      ended = false;
      failed = false;
    });
    issue();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final issued = invite;
    final request = claim;
    final expired = issued != null && left <= 0;
    final done = ended || expired || approved;
    final compact =
        TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width) == TRAdaptiveWidthClass.compact;
    final review = request != null && request.fingerprint != null && !done && !failed;
    return TREditor(
      title: Text(review ? l.linkVerify : l.linkDevice),
      busy: busy,
      cancelLabel: done
          ? l.connectClose
          : review
          ? l.linkReject
          : l.commonCancel,
      confirmDiscard: cancel,
      content: TRFlowColumn.fields(
        children: [
          AppText.paneTitle(widget.account.email),
          if (approved)
            Text(l.connectApproved)
          else if (expired)
            Text(l.connectExpired)
          else if (failed)
            ErrorAlert(l.connectFailure)
          else if (ended)
            Text(l.connectEnded)
          else if (issued == null)
            Text(l.linkPreparing)
          else ...[
            if (review) ...[
              AppText.paneTitle(quotedSiteText(request.name!)),
              Text(l.loginDeviceCheck),
            ] else ...[
              Text(l.linkScan),

              ConnectInviteQr(
                link: issued.link,
                expiresAt: issued.expiresAt,
                semanticsLabel: l.connectQrLabel,
              ),
            ],
            AppText.support(l.connectExpiry(left)),
          ],
          if (compact && (approved || review))
            TRButton(
              appearance: AppAction.auxiliary,
              onPressed: busy ? null : () => Navigator.maybePop(context),
              child: Text(approved ? l.connectClose : l.linkReject),
            ),
        ],
      ),
      primaryAction: approved
          ? const SizedBox.shrink()
          : failed || expired || ended
          ? TRButton(intent: AppAction.commit, onPressed: busy ? null : renew, child: Text(l.linkNew))
          : review
          ? TRButton(
              intent: AppAction.commit,
              onPressed: busy ? null : () => approve(request),
              child: Text(l.linkAllow),
            )
          : const SizedBox.shrink(),
    );
  }
}
