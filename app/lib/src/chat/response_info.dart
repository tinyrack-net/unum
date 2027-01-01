import '../product_layout.dart' show AppGap;

import 'package:intl/intl.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../control_sizes.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../text_roles.dart';

class ResponseInfoButton extends StatelessWidget implements TRGhostIconSlot {
  const ResponseInfoButton({required this.calls, this.total, super.key});

  final List<ResponseUsageCall> calls;
  final ResponseUsageTotal? total;

  @override
  TRUiSize ghostIconSize(BuildContext context) => UnumSize.secondary(context);

  @override
  Widget build(BuildContext context) {
    final title = context.l10n.chatResponseInfo;
    return TRAdaptivePanel(
      title: Text(title),
      placement: TRLayerPlacement.topStart,
      width: TRPanelWidth.medium,
      triggerBuilder: (_, toggle) => TRIconButton(
        appearance: AppAction.auxiliary,
        uiSize: ghostIconSize(context),
        label: title,
        icon: const Icon(LucideIcons.info),
        onPressed: toggle,
      ),
      contentBuilder: (_) => _ResponseInfo(calls, total),
    );
  }
}

class _ResponseInfo extends StatelessWidget {
  const _ResponseInfo(this.calls, this.total);
  final List<ResponseUsageCall> calls;
  final ResponseUsageTotal? total;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final numbers = NumberFormat.decimalPattern(l.localeName);
    final percent = NumberFormat.decimalPercentPattern(locale: l.localeName, decimalDigits: 1)
      ..minimumFractionDigits = 0;
    var partial = false;
    int? sum(int? Function(ResponseUsageCall) read) {
      var reported = 0, total = 0;
      for (final call in calls) {
        if (read(call) case final value?) {
          reported++;
          total += value;
        }
      }
      if (reported == 0) return null;
      if (reported < calls.length) partial = true;
      return total;
    }

    // Input already includes cache reads and writes. Only paired counters
    // belong in the ratio; a missing read count is not a measured miss.
    var input = 0, hits = 0, measured = 0;
    for (final call in calls) {
      if (call case ResponseUsageCall(input: final n?, cacheRead: final read?)
          when n > 0 && read >= 0 && read <= n) {
        input += n;
        hits += read;
        measured++;
      }
    }
    if (measured > 0 && measured < calls.length) partial = true;

    Widget metric(String label, String value) => Row(
      spacing: AppGap.of(context).inline,
      children: [
        Expanded(child: AppText.support(label)),
        AppText.label(value),
      ],
    );

    String format(int? n) => n == null ? l.chatNotReported : numbers.format(n);
    List<Widget> metrics(ResponseUsageTotal usage, int? tokens) => [
      metric(
        l.chatCacheHitRate,
        usage.pairedInput > 0 ? percent.format(usage.pairedRead / usage.pairedInput) : l.chatNotReported,
      ),
      metric(l.chatTotalTokens, format(tokens)),
      metric(l.chatInputTokens, format(usage.input)),
      metric(l.chatOutputTokens, format(usage.output)),
      metric(l.chatCacheRead, format(usage.cacheRead)),
      metric(l.chatCacheCreation, format(usage.cacheCreation)),
      metric(l.chatReasoningTokens, format(usage.reasoning)),
      if (usage.partial) AppText.caption(l.chatUsagePartial),
    ];

    Widget cumulative(ResponseUsageTotal usage) {
      final tokens = switch (usage) {
        ResponseUsageTotal(input: final i?, output: final o?) => i + o,
        _ => null,
      };
      return TRCollapsible(
        trigger: Row(
          spacing: AppGap.of(context).inline,
          children: [
            Expanded(child: Text(l.chatConversationTotal)),
            AppText.support(tokens == null ? l.chatNotReported : l.chatTokenCount(numbers.format(tokens))),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: AppGap.of(context).inline,
          children: [
            metric(l.chatResponseCount, l.chatUsageCount(numbers.format(usage.responses))),
            ...metrics(usage, tokens),
          ],
        ),
      );
    }

    final tokens = sum(
      (call) => switch (call) {
        ResponseUsageCall(input: final i?, output: final o?) => i + o,
        _ => null,
      },
    );
    final current = ResponseUsageTotal(
      responses: 1,
      pairedInput: input,
      pairedRead: hits,
      input: sum((call) => call.input),
      output: sum((call) => call.output),
      cacheRead: sum((call) => call.cacheRead),
      cacheCreation: sum((call) => call.cacheCreation),
      reasoning: sum((call) => call.reasoning),
      partial: partial,
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: AppGap.of(context).inline,
      children: [
        AppText.label(calls.map((call) => call.model).toSet().join(' · ')),
        if (calls.length > 1) metric(l.chatModelCalls, l.chatUsageCount(numbers.format(calls.length))),
        ...metrics(current, tokens),
        if (total case final usage? when usage.responses > 1) cumulative(usage),
      ],
    );
  }
}
