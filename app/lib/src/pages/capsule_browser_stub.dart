import 'package:flutter/widgets.dart';

import '../core_client.dart';
import '../queries.dart';
import 'capsule_refresh.dart';

class CapsuleBrowser extends StatelessWidget {
  const CapsuleBrowser({
    required SessionQueries queries,
    required CapsuleSummary card,
    bool covered = false,
    required VoidCallback onFailure,
    CapsuleRefresh? refresh,
    VoidCallback? onLoaded,
    super.key,
  });
  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

Future<bool> capsuleBrowserAvailable() async => false;

class StaticHtmlSurface extends StatelessWidget {
  const StaticHtmlSurface({
    required String document,
    required this.fallback,
    bool thumbnail = false,
    this.interactive = false,
    bool model = false,
    required bool dark,
    super.key,
  });
  final Widget fallback;
  final bool interactive;
  @override
  Widget build(BuildContext context) => fallback;
}
