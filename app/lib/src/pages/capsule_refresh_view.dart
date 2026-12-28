part of 'capsules_page.dart';

enum _Consent { saved, allow }

String _site(String url) => url.replaceFirst('https://', '');

/// Everything a refresh may reach, stated before it is allowed.
class _RefreshScope extends StatelessWidget {
  const _RefreshScope(this.request);
  final RefreshRequest request;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final tools = {for (final call in request.calls) describeAction(call, null, messages: l).label};
    return TRSettingsGroup(
      children: [
        for (final rule in request.blockers)
          TRNavigationRow.staticContent(
            leading: Icon(rule.action == 'dismiss' ? LucideIcons.mousePointerClick : LucideIcons.clock),
            label: Text(rule.type == 'modal' ? l.blockerModal : l.blockerLoading),
            description: TRFlowColumn.related(
              children: [
                AppText.detail(
                  [
                    rule.action == 'dismiss' ? l.blockerDismiss : l.blockerWait,
                    if (rule.timeoutMs case final ms?) '${l.blockerTimeout}: $ms ms',
                    if (rule.onResolved == 'report_error') l.blockerReport,
                  ].join('\n'),
                ),
                if (rule.message case final message?)
                  AppText.support('${l.blockerMessage}: ${quotedSiteText(message)}'),
                if (rule.button case final button?)
                  AppText.support('${l.blockerButton}: ${quotedSiteText(button)}'),
              ],
            ),
          ),
        for (final (icon, label, values) in [
          (LucideIcons.globe, l.capsuleRefreshSites, request.sites.map(_site)),
          (LucideIcons.send, l.reviewSend, request.sends.map(_site)),
          (LucideIcons.userRound, l.capsuleRefreshProfile, [?request.profileName]),
          (LucideIcons.wrench, l.capsuleRefreshTools, tools),
        ])
          if (values.isNotEmpty)
            TRNavigationRow.staticContent(
              leading: Icon(icon),
              label: Text(label),
              // Rows default to one line. Consent must never hide a site or tool.
              description: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final value in values) Text(value, maxLines: 20, overflow: TextOverflow.visible),
                ],
              ),
            ),
      ],
    );
  }
}

/// One decision for running the page and refreshing it. Null means the owner
/// left without opening. Declining the refresh still opens the saved data.
Future<_Consent?> _askRefresh(
  BuildContext context,
  RefreshRequest request, {
  bool browser = false,
  bool opening = true,
}) => showTRDialog<_Consent>(
  context: context,
  barrierDismissible: false,
  builder: (c) {
    final l = c.l10n;
    void answer(_Consent? value) {
      if (ModalRoute.isCurrentOf(c) == true) Navigator.pop(c, value);
    }

    return TRDialog(
      title: Text(l.capsuleRefreshPrompt),
      content: TRSettingsForm(
        children: [
          AppText.support(request.profile == null ? l.capsuleRefreshToolsWarning : l.capsuleRefreshWarning),
          _RefreshScope(request),
          if (browser) AppText.support(l.capsuleBrowserWarning),
        ],
      ),
      actions: TRActionGroup(
        alignment: WrapAlignment.end,
        children: [
          // Without a pending browser decision, declining simply opens.
          if (browser || !opening)
            TRButton(
              appearance: AppAction.cancel,
              onPressed: () => answer(null),
              child: Text(l.commonCancel),
            ),
          if (opening)
            TRButton(
              appearance: browser ? AppAction.alternative : AppAction.cancel,
              onPressed: () => answer(_Consent.saved),
              child: Text(l.capsuleRefreshSaved),
            ),
          TRButton(
            intent: AppAction.commit,
            onPressed: () => answer(_Consent.allow),
            child: Text(opening ? l.capsuleBrowserGrant : l.capsuleRefreshAllow),
          ),
        ],
      ),
    );
  },
);

/// The owner's "not now", per capsule and exact declaration. A capsule that
/// later asks for more is reviewed again.
abstract final class _Declined {
  static final _memory = <String, String>{};
  static String? _key(AppSession session, String id) {
    final config = session.config;
    if (config?.token == null || session.isDemo) return null;
    return 'capsule.refresh.declined.${session.preferenceScope}.$id';
  }

  static Future<bool> contains(AppSession session, PodSummary pod) async {
    final key = _key(session, pod.id);
    if (key == null) return false;
    final saved = _memory[key] ?? (await SharedPreferences.getInstance()).getString(key);
    return saved == pod.refreshRequest!.fingerprint;
  }

  static Future<void> add(AppSession session, PodSummary pod) async {
    final key = _key(session, pod.id);
    if (key == null) return;
    final value = _memory[key] = pod.refreshRequest!.fingerprint;
    await (await SharedPreferences.getInstance()).setString(key, value);
  }
}

/// App chrome above the capsule. The page below stays as it was.
class _RefreshNotice extends StatelessWidget {
  const _RefreshNotice(this.refresh, {required this.signIn, required this.reload});
  final CapsuleRefresh refresh;
  final VoidCallback? signIn;
  final VoidCallback reload;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: refresh,
    builder: (context, _) {
      final l = context.l10n;
      final time = refresh.dataAt;
      final data = time == null
          ? l.capsuleDataUnknown
          : l.capsuleDataFrom(DateFormat.yMMMd(l.localeName).add_jm().format(time));
      final state = refresh.busy ? RefreshState.running : refresh.status?.state;
      final failure = switch (state) {
        RefreshState.failed => (l.capsuleRefreshFailed, TRStatusVariant.danger, LucideIcons.circleAlert),
        RefreshState.needsAttention => (
          l.capsuleRefreshAttention,
          TRStatusVariant.warning,
          LucideIcons.triangleAlert,
        ),
        RefreshState.loginRequired => (l.capsuleRefreshLogin, TRStatusVariant.warning, LucideIcons.logIn),
        _ => null,
      };
      final line = [
        if (refresh.offline)
          l.capsuleRefreshOffline
        else if (state == RefreshState.running)
          l.capsuleRefreshRunning
        else if (state == RefreshState.cancelled)
          l.capsuleRefreshCancelled,
        data,
      ].join(' · ');
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: TRLayoutGap.pageInset, vertical: TRLayoutGap.inline),
        child: failure == null || refresh.offline
            ? Row(
                spacing: TRLayoutGap.inline,
                children: [
                  if (state == RefreshState.running && !refresh.offline)
                    const TRSpinner(uiSize: TRVisualSize.sm, variant: TRSpinnerVariant.muted),
                  Expanded(child: Semantics(liveRegion: true, child: AppText.support(line))),
                ],
              )
            : TRAlert(
                variant: failure.$2,
                icon: Icon(failure.$3),
                title: Text(failure.$1),
                description: Text(
                  [
                    if (refresh.status?.message case final message?
                        when message.trim().isNotEmpty && state != RefreshState.loginRequired)
                      l.serverError(message.trim()),
                    data,
                  ].join('\n'),
                ),
                actions: [
                  if (refresh.changed)
                    TRButton(appearance: AppAction.retry, onPressed: reload, child: Text(l.capsuleReload))
                  else if (!refresh.denied)
                    if (state == RefreshState.loginRequired && signIn != null)
                      TRButton(intent: AppAction.commit, onPressed: signIn, child: Text(l.capsuleSignInAgain))
                    else
                      TRButton(
                        appearance: AppAction.retry,
                        onPressed: refresh.force,
                        child: Text(l.commonTryAgain),
                      ),
                ],
              ),
      );
    },
  );
}
