import 'package:flutter/widgets.dart';

import '../core_client.dart';
import '../queries.dart';

class PodBrowser extends StatelessWidget {
  const PodBrowser({
    required SessionQueries queries,
    required PodSummary pod,
    required VoidCallback onFailure,
    super.key,
  });
  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

Future<bool> podBrowserAvailable() async => false;

class StaticHtmlSurface extends StatelessWidget {
  const StaticHtmlSurface({
    required String document,
    required this.fallback,
    bool thumbnail = false,
    bool interactive = false,
    this.pointerEnabled = true,
    bool model = false,
    required bool dark,
    super.key,
  });
  final bool pointerEnabled;
  final Widget fallback;
  @override
  Widget build(BuildContext context) => fallback;
}
