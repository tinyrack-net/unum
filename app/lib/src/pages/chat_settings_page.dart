import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../command_lane.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../live_resources.dart';
import '../queries.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../widgets.dart';
import 'settings_page.dart' show SettingsCategory;

class ChatSettingsPage extends StatefulWidget {
  const ChatSettingsPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;

  @override
  State<ChatSettingsPage> createState() => _ChatSettingsPageState();
}

class _ChatSettingsPageState extends State<ChatSettingsPage>
    with CommandLane, SettingsAsyncAction, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  ChatSettings? settings;

  @override
  void initState() {
    super.initState();
    settings = widget.session.queries.peek(Queries.chatSettings);
    watchResources(widget.session, {'chat_settings'}, () async {
      if (busy) throw const RetryResource();
      await runRead(load);
      if (error != null) throw const RetryResource();
    });
    runRead(() => load(initial: true));
  }

  Future<void> load({bool initial = false}) async {
    settings = await widget.session.queries.fetch(
      Queries.chatSettings,
      staleTime: initial ? widget.session.queries.settingsFreshness : Duration.zero,
    );
  }

  Widget picker(ChatSetting field, String? value, String label) {
    final l = context.l10n;
    if (value == null) {
      return TRSelect<String>.loading(
        key: ValueKey(field),
        label: label,
        inlineValue: true,
        loadingLabel: l.demoLoading,
      );
    }
    return TRSelect<String>.controlled(
      key: ValueKey(field),
      presentation: TRSelectPresentation.adaptive(context),
      label: label,
      inlineValue: true,
      enabled: !busy,
      value: value,
      items: switch (field) {
        ChatSetting.defaultSendMode => [
          TRSelectItem(value: SendMode.steer.wire, label: l.sendModeSteer, description: l.sendModeSteerHelp),
          TRSelectItem(
            value: SendMode.followUp.wire,
            label: l.sendModeQueue,
            description: l.sendModeQueueHelp,
          ),
          TRSelectItem(
            value: SendMode.interrupt.wire,
            label: l.sendModeInterrupt,
            description: l.sendModeInterruptHelp,
          ),
        ],
        ChatSetting.steeringMode || ChatSetting.followUpMode => [
          TRSelectItem(
            value: QueueMode.all.wire,
            label: l.chatAllTogether,
            description: field == ChatSetting.steeringMode ? l.chatSteerAllOption : l.chatQueueAllOption,
          ),
          TRSelectItem(
            value: QueueMode.oneAtATime.wire,
            label: l.chatOneAtATime,
            description: field == ChatSetting.steeringMode ? l.chatSteerOneOption : l.chatQueueOneOption,
          ),
        ],
      },
      onValueChange: (mode) {
        if (mode == null || mode == value) return;
        run(() async {
          settings = await widget.session.api.updateChatSetting(field, mode);
        });
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final section = Section.list(
      key: SettingsTarget.anchor(context, 'sending'),
      title: l.settingsChatSending,
      description: l.scopeAll,
      children: [
        picker(ChatSetting.defaultSendMode, settings?.defaultSendMode.wire, l.chatDefaultSend),
        picker(ChatSetting.steeringMode, settings?.steeringMode.wire, l.chatSteerHandling),
        picker(ChatSetting.followUpMode, settings?.followUpMode.wire, l.chatQueueHandling),
      ],
    );
    return SettingsPage(
      pattern: const Preferences(),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.chat),
      error: error,
      retry: retryRead,
      children: [
        ListenableBuilder(
          listenable: Listenable.merge([widget.session.groupTools, widget.session.pageTurns]),
          builder: (context, _) => Section.list(
            key: SettingsTarget.anchor(context, 'display'),
            title: l.settingsChatDisplay,
            description: l.scopeDevice,
            children: [
              TRNavigationRow.toggle(
                label: Text(l.chatPageTurns),
                checked: widget.session.pageTurns.value,
                onChanged: widget.session.setPageTurns,
              ),
              TRNavigationRow.toggle(
                label: Text(l.chatGroupTools),
                checked: widget.session.groupTools.value,
                onChanged: widget.session.setGroupTools,
              ),
            ],
          ),
        ),
        if (settings != null || error == null) section,
      ],
    );
  }
}
