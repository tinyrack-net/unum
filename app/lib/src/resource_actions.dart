import 'package:flutter/widgets.dart';

import 'command_lane.dart';
import 'core_client.dart';
import 'l10n/localization.dart';
import 'session.dart';

/// Collections whose rows can change independently. A refresh supersedes
/// earlier reads but cannot acknowledge an unrelated row's write failure.
mixin ResourceActions<T extends StatefulWidget> on State<T>, CommandLane<T> {
  AppSession get session;
  int _version = 0;
  bool _loading = false;
  final _errors = <Object, String>{};
  String? _readError;
  bool get refreshing => _loading;
  bool get readFailed => _readError != null;
  String? get error => _errors.values.lastOrNull ?? _readError;
  bool current(int version) => mounted && version == _version;

  Future<void> refreshParts(Future<void> Function(int) read) async {
    if (!mounted) return;
    final version = ++_version;
    _loading = true;
    if (_readError != null) setState(() => _readError = null);
    try {
      await read(version);
    } finally {
      if (current(version)) _loading = false;
    }
  }

  /// Fetches settle separately. Apply the same freshness test to a response
  /// and its error, including a write that superseded just this section.
  Future<void> readPart<R>(
    int version,
    Future<R> Function() fetch,
    ValueChanged<R> apply, {
    bool Function()? valid,
  }) async {
    final owner = session;
    bool active() => current(version) && (valid?.call() ?? true);
    try {
      final value = await fetch();
      if (active()) setState(() => apply(value));
    } on Exception catch (e) {
      if (!active()) return;
      if (e is ApiException && e.unauthorized) {
        await owner.unauthorized();
      } else {
        setState(() => _readError = e is ApiException ? e.message : context.l10n.errorResponse);
      }
    }
  }

  Future<void> reconcile(Future<void> Function() read) async {
    if (!mounted || refreshing) return;
    setState(_errors.clear);
    await read();
  }

  Future<bool> writeResource(
    Object key,
    Future<void> Function() task, {
    Future<bool> Function()? confirm,
  }) async {
    var succeeded = false;
    final accepted = await runCommand(
      () async {
        final owner = session;
        try {
          await task();
          succeeded = true;
        } on Exception catch (e) {
          if (e is ApiException && e.unauthorized) {
            await owner.unauthorized();
          } else if (mounted) {
            setState(() => _errors[key] = e is ApiException ? e.message : context.l10n.errorResponse);
          }
        }
      },
      key: key,
      confirm: confirm,
      onStart: () => _errors.remove(key),
    );
    return accepted && succeeded;
  }
}
