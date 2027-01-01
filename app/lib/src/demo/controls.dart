import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import 'demo_session.dart';
import 'options.dart';

class DemoControls extends StatefulWidget {
  const DemoControls({required this.backend, required this.apply, required this.hide, super.key});
  final DemoBackend backend;
  final ValueChanged<Set<DemoFlag>> apply;
  final VoidCallback hide;
  @override
  State<DemoControls> createState() => _DemoControlsState();
}

class _DemoControlsState extends State<DemoControls> {
  late final flags = {...widget.backend.flags};
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final gate = widget.backend.gate;
    final available = availableFlags(widget.backend.scenario);
    Widget choice(String title, Map<DemoFlag, String> options) => TRSelect<String>.controlled(
      presentation: TRSelectPresentation.adaptive(context),
      inlineValue: true,
      label: title,
      width: double.infinity,
      value: options.keys.where(flags.contains).firstOrNull?.name ?? 'default',
      items: [
        TRSelectItem(value: 'default', label: l.commonDefault),
        for (final e in options.entries) TRSelectItem(value: e.key.name, label: e.value),
      ],
      onValueChange: (v) => setState(() {
        flags.removeAll(options.keys);
        if (v != null && v != 'default') flags.add(DemoFlag.values.byName(v));
      }),
    );
    final switches = {
      DemoFlag.longNames: l.demoNames,
      DemoFlag.longChat: l.demoLong,
      DemoFlag.files: l.demoAttachments,
      DemoFlag.tools: l.demoTools,
      DemoFlag.offline: l.projectOffline,
    };
    return ListView(
      children: [
        TRFlowColumn.group(
          mainAxisSize: MainAxisSize.max,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            ListenableBuilder(
              listenable: gate,
              builder: (context, _) => TRSettingsForm(
                children: [
                  if (gate.waiting)
                    TRNavigationRow(disclosure: false, onPressed: gate.resume, label: Text(l.demoResume))
                  else
                    TRSelect<NextResult>.controlled(
                      presentation: TRSelectPresentation.adaptive(context),
                      inlineValue: true,
                      label: l.demoNextRequest,
                      width: double.infinity,
                      value: gate.next,
                      items: [
                        for (final e in {
                          NextResult.normal: l.commonDefault,
                          NextResult.delayed: l.demoDelay,
                          NextResult.forbidden: 'HTTP 403',
                          NextResult.serverError: 'HTTP 503',
                          NextResult.offline: l.demoOffline,
                          NextResult.hold: l.demoHold,
                        }.entries)
                          TRSelectItem(value: e.key, label: e.value),
                      ],
                      onValueChange: (v) {
                        if (v != null) gate.arm(v);
                      },
                    ),
                  if (available.contains(DemoFlag.single))
                    choice(l.demoData, {DemoFlag.single: l.demoSingle, DemoFlag.many: l.demoMany}),
                  if (available.contains(DemoFlag.loading))
                    choice(l.demoReadFailure, {DemoFlag.loading: l.demoLoading, DemoFlag.error: l.demoError}),
                ],
              ),
            ),
            if (available.isNotEmpty) ...[
              TRListCard(
                children: [
                  for (final e in switches.entries)
                    if (available.contains(e.key))
                      TRNavigationRow.toggle(
                        label: Text(e.value),
                        checked: flags.contains(e.key),
                        onChanged: (v) => setState(() {
                          if (v) {
                            flags.add(e.key);
                          } else {
                            flags.remove(e.key);
                          }
                        }),
                      ),
                ],
              ),
              TRButton(onPressed: () => widget.apply(flags), child: Text(l.commonApply)),
            ],
            TRButton(onPressed: widget.hide, child: Text(l.demoHide)),
          ],
        ),
      ],
    );
  }
}
