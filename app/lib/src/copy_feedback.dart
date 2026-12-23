import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'l10n/localization.dart';

/// Only the latest request for the current content may publish feedback.
Future<bool> copyWithFeedback(
  BuildContext context,
  String text, {
  required bool Function() current,
  bool toastOnSuccess = true,
}) async {
  var success = false;
  try {
    // Clipboard.setData uses OptionalMethodChannel, which silently treats a
    // missing plugin as a successful void response. Require a real reply.
    final platform = SystemChannels.platform;
    await MethodChannel(
      platform.name,
      platform.codec,
    ).invokeMethod<void>('Clipboard.setData', {'text': text});
    success = true;
  } on PlatformException {
    // Clipboard access may be denied by the host.
  } on MissingPluginException {
    // The platform may not provide a clipboard.
  }
  if (!context.mounted || !current()) return false;
  if (!success || toastOnSuccess) {
    TRToast.show(
      context,
      message: success ? context.l10n.chatCopied : context.l10n.copyFailed,
      variant: success ? TRStatusVariant.success : TRStatusVariant.danger,
    );
  }
  return success;
}

mixin CopyFeedback<T extends StatefulWidget> on State<T> {
  Timer? _reset;
  int _request = 0;
  bool get copied => _reset != null;
  Object copyIdentity(T widget);

  void _invalidate() {
    _request++;
    _reset?.cancel();
    _reset = null;
  }

  @override
  void didUpdateWidget(T oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (copyIdentity(oldWidget) != copyIdentity(widget)) _invalidate();
  }

  @override
  void dispose() {
    _invalidate();
    super.dispose();
  }

  Future<void> copyText(String text) async {
    setState(_invalidate);
    final request = _request;
    final success = await copyWithFeedback(
      context,
      text,
      current: () => request == _request,
      toastOnSuccess: false,
    );
    if (!mounted || !success || request != _request) return;
    setState(() {
      _reset = Timer(TRMotion.feedback, () => setState(_invalidate));
    });
  }
}
