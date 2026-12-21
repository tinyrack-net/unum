import 'package:flutter/widgets.dart';

import '../core_client.dart';

class PodBrowser extends StatelessWidget {
  const PodBrowser({
    required CoreApi api,
    required PodSummary pod,
    required VoidCallback onFailure,
    super.key,
  });
  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

Future<bool> podBrowserAvailable() async => false;
