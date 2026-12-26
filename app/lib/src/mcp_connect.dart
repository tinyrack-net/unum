import 'package:unum_app/src/l10n/localization.dart';

import 'dart:async';

import 'package:url_launcher/url_launcher.dart';

import 'core_client.dart';

/// Opens the sign-in for an OAuth MCP server in the browser and waits until
/// the server reports it connected (the sign-in finishes in another window,
/// on the server's own callback page).
///
/// Returns the server once connected, or throws when the sign-in cannot
/// start or [timeout] passes.
Future<McpServerInfo> signInMcp(
  CoreApi api,
  String id, {
  Duration timeout = const Duration(minutes: 10),
}) async {
  final url = await api.connectMcp(id);
  final opened = await launchUrl(Uri.parse(url), webOnlyWindowName: '_blank');
  if (!opened) throw ApiException(0, currentMessages.mcpCouldNotOpenTheSignInPage);
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(seconds: 2));
    final s = await api.mcpServer(id);
    if (s.connection == 'connected') return s;
  }
  throw ApiException(0, currentMessages.mcpTheSignInDidNotFinishTry);
}
