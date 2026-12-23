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
    watchResources(widget.session, {'chat_settings'}, () async {
      if (busy) throw const RetryResource();
      await runRead(load);
      if (error != null) throw const RetryResource();
    });
    runRead(load);
  }

  Future<void> load() async {
    settings = await widget.session.queries.fetch(Queries.chatSettings);
  }

  Widget picker(ChatSetting field, String? value, String label, String help) {
    final l = context.l10n;
    if (value == null) {
      return TRSelect<String>.loading(
        key: ValueKey(field),
        label: label,
        helperText: help,
        loadingLabel: l.demoLoading,
      );
    }
    return TRSelect<String>.controlled(
      key: ValueKey(field),
      presentation: TRSelectPresentation.adaptive(context),
      label: label,
      helperText: help,
      enabled: !busy,
      value: value,
      items: field == ChatSetting.defaultSendMode
          ? [
              TRSelectItem(value: SendMode.steer.wire, label: l.chatSteer),
              TRSelectItem(value: SendMode.followUp.wire, label: l.chatQueueHint),
            ]
          : [
              TRSelectItem(value: QueueMode.all.wire, label: l.chatAllTogether),
              TRSelectItem(value: QueueMode.oneAtATime.wire, label: l.chatOneAtATime),
            ],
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
      title: l.chatQueueTitle,
      children: [
        picker(
          ChatSetting.defaultSendMode,
          settings?.defaultSendMode.wire,
          l.chatDefaultSend,
          l.chatDefaultSendDescription,
        ),
        picker(ChatSetting.steeringMode, settings?.steeringMode.wire, l.chatSteer, l.chatSteeringDescription),
        picker(
          ChatSetting.followUpMode,
          settings?.followUpMode.wire,
          l.chatQueueHint,
          l.chatFollowUpsDescription,
        ),
      ],
    );
    return SettingsPage(
      pattern: const Preferences(),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.chat),
      error: error,
      retry: retryRead,
      children: [if (settings != null || error == null) section],
    );
  }
}
