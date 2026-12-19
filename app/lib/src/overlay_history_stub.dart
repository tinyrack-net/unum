import 'package:material_ui/material_ui.dart';

List<NavigatorObserver> overlayHistory() => const [];

void afterOverlayPop(NavigatorState navigator, VoidCallback navigate) => navigate();
