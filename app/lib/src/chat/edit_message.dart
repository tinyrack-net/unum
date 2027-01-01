import '../product_layout.dart' show AppGap;
import '../action_roles.dart';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';

import '../core_client.dart';

typedef _Edit = ({String text, List<String> keepAttachments});

Future<({String text, List<String> keepAttachments})?> editMessage(
  BuildContext context,
  String text,
  List<ChatAttachment> files,
) {
  final available = files.where((file) => file.removal == null).toList();
  final keep = available.map((file) => file.id).toSet();
  var draft = text;
  return showTRDialog<_Edit>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, update) {
        final l = context.l10n;
        void submit() {
          Navigator.pop<_Edit>(context, (
            text: draft.trim(),
            keepAttachments: [
              for (final file in available)
                if (keep.contains(file.id)) file.id,
            ],
          ));
        }

        return TRDialog(
          title: Text(l.chatEditMessage),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppGap.of(context).inline,
              children: [
                Text(l.chatEditWarning),
                TRTextField(
                  autofocus: true,
                  initialValue: text,
                  placeholder: l.chatMessageUnum,
                  minLines: 3,
                  maxLines: 8,
                  onChanged: (value) => update(() => draft = value),
                ),
                if (available.isNotEmpty)
                  TRListCard(
                    header: Text(l.chatEditKeepAttachments),
                    children: [
                      for (final file in available)
                        Row(
                          spacing: AppGap.of(context).inline,
                          children: [
                            TRCheckbox(
                              semanticLabel: file.name,
                              checked: keep.contains(file.id),
                              onCheckedChange: (checked) => update(() {
                                if (checked) {
                                  keep.add(file.id);
                                } else {
                                  keep.remove(file.id);
                                }
                              }),
                            ),
                            Expanded(child: Text(file.name)),
                          ],
                        ),
                    ],
                  ),
              ],
            ),
          ),
          actions: TRActionGroup(
            alignment: WrapAlignment.end,
            children: [
              TRButton(
                appearance: AppAction.cancel,
                onPressed: () => Navigator.pop(context),
                child: Text(l.commonCancel),
              ),
              TRButton(
                intent: AppAction.commit,
                onPressed: draft.trim().isEmpty && keep.isEmpty ? null : submit,
                child: Text(l.chatEditSend),
              ),
            ],
          ),
        );
      },
    ),
  );
}
