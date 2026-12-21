import 'package:flutter/services.dart';

import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../device/updates.dart';
import '../l10n/localization.dart';
import '../session.dart';

class AboutPage extends StatefulWidget {
  const AboutPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;

  @override
  State<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends State<AboutPage> {
  final info = PackageInfo.fromPlatform();
  final _preview = ValueNotifier<bool?>(false);
  @override
  void dispose() {
    _preview.dispose();
    super.dispose();
  }

  final clock = Stopwatch();
  int taps = 0;
  Future<void> tap() async {
    final l = context.l10n;
    if (widget.session.developer) {
      TRToast.show(context, message: l.developerAlready, variant: TRStatusVariant.neutral);
      return;
    }
    if (taps == 5) return;
    if (clock.elapsed > const Duration(seconds: 2)) taps = 0;
    clock
      ..reset()
      ..start();
    taps++;
    if (taps < 5) {
      if (taps >= 3) {
        TRToast.show(context, message: l.developerTaps(5 - taps), variant: TRStatusVariant.neutral);
      }
      return;
    }
    try {
      await widget.session.setDeveloper(true);
      if (mounted) {
        TRToast.show(context, message: l.developerEnabled, variant: TRStatusVariant.success);
      }
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted) {
        TRToast.show(context, message: e.message, variant: TRStatusVariant.danger);
      }
    } finally {
      taps = 0;
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final l = context.l10n;
    final address = CoreConfig.normalize(session.config!.baseUrl);
    return SettingsPage(
      pattern: const Information(),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.about),
      children: [
        FutureBuilder(
          future: info,
          builder: (context, snapshot) {
            Widget group(TRNavigationRow? update) => ValueListenableBuilder<bool?>(
              valueListenable: session.isDemo ? _preview : automaticUpdates,
              builder: (context, enabled, _) => TRSettingsGroup(
                children: [
                  TRNavigationRow(
                    leading: const Icon(LucideIcons.tag),
                    label: Text(l.appVersionLabel),
                    description: Text(
                      snapshot.data?.version ?? (snapshot.hasError ? l.commonUnavailable : '…'),
                    ),
                    disclosure: false,
                    onPressed: tap,
                  ),
                  ?update,
                  if ((session.isDemo || update != null) && enabled != null)
                    TRNavigationRow.staticContent(
                      leading: const Icon(LucideIcons.download),
                      label: Text(l.updateAutomatic),
                      trailing: TRSwitch(
                        checked: enabled,
                        semanticLabel: l.updateAutomatic,
                        onCheckedChange: (v) async {
                          if (session.isDemo) {
                            _preview.value = v;
                            return;
                          }
                          try {
                            await setAutomaticUpdates(v);
                          } catch (_) {
                            if (context.mounted) {
                              TRToast.show(context, message: l.updateFailed, variant: TRStatusVariant.danger);
                            }
                          }
                        },
                      ),
                    ),
                  TRNavigationRow(
                    leading: const Icon(LucideIcons.server),
                    label: Text(l.authAddress),
                    description: Text(address),
                    trailing: TRTooltip(message: l.commonCopy, child: const Icon(LucideIcons.copy)),
                    disclosure: false,
                    onPressed: () async {
                      try {
                        await Clipboard.setData(ClipboardData(text: address));
                        if (context.mounted) {
                          TRToast.show(context, message: l.addressCopied, variant: TRStatusVariant.success);
                        }
                      } on PlatformException {
                        if (context.mounted) {
                          TRToast.show(context, message: l.copyFailed, variant: TRStatusVariant.danger);
                        }
                      }
                    },
                  ),
                ],
              ),
            );
            return !session.isDemo && updatesEnabled
                ? UpdateRow(device: session.device, builder: group)
                : group(null);
          },
        ),
      ],
    );
  }
}
