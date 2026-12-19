import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../device/updates.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../widgets.dart';
import 'developer_page.dart';

class AboutPage extends StatelessWidget {
  const AboutPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final colors = context.tinyrackTheme;
    final address = CoreConfig.normalize(session.config!.baseUrl);
    return PageBody(
      header: TRPaneHeader(leading: leading, title: Text(l.settingsAbout), contentMaxWidth: pageMaxWidth),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Column(
              spacing: TRSpacing.twoExtraLarge,
              children: [
                Column(
                  spacing: TRSpacing.medium,
                  children: [
                    const SizedBox(height: TRSpacing.large),
                    Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: colors.primary,
                        borderRadius: const BorderRadius.all(TRRadii.extraLarge),
                      ),
                      child: Icon(LucideIcons.sparkles, size: 36, color: colors.onPrimary),
                    ),
                    const TRText('Unum', variant: TRTextVariant.headingLg),
                  ],
                ),
                TRCard(
                  padding: TRCardPadding.sm,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      VersionButton(session: session),
                      if (updatesEnabled) ...[
                        const TRSeparator(),
                        TRNavigationRow(
                          leading: const Icon(LucideIcons.refreshCw),
                          label: Text(l.updateCheck),
                          onPressed: () => checkUpdates(context, session.device, manual: true),
                        ),
                      ],
                      const TRSeparator(),
                      TRNavigationRow(
                        leading: const Icon(LucideIcons.server),
                        label: Text(l.authAddress),
                        description: Text(address),
                        trailing: TRTooltip(message: l.commonCopy, child: const Icon(LucideIcons.copy)),
                        disclosure: false,
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(text: address));
                          if (context.mounted) snack(context, l.chatCopied);
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
