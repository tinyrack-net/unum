@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/notifications/platform.dart';
import 'package:web/web.dart' as web;

@JS('eval')
external void _install(JSString script);

void main() {
  test('permission is explicit, mobile excluded, focus matches the document', () async {
    final alerts = SystemAlerts();
    addTearDown(alerts.dispose);
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(alerts.supported, isFalse);
      expect(await alerts.requestPermission(), isFalse);
    }
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(alerts.focused, web.document.hasFocus() && web.document.visibilityState == 'visible');
    final original = globalContext['Notification'];
    addTearDown(() => globalContext['Notification'] = original);
    globalContext['Notification'] = null;
    expect(alerts.supported, isFalse);
    _install(
      '''
      window.Notification = class {
        static permission = 'default';
        static requestPermission() { this.permission = 'granted'; return Promise.resolve('granted'); }
        constructor(title, options) { this.title = title; this.body = options.body; window.Notification.last = this; }
        close() { this.closed = true; }
      };
    '''
          .toJS,
    );
    final api = globalContext['Notification'] as JSObject;
    var clicks = 0;
    Future<void> send() => alerts.show(id: 's', title: 'title', body: 'message', onClick: () => clicks++);
    await send();
    expect(web.Notification.permission, 'default');
    expect(api['last'], isNull);
    api['permission'] = 'denied'.toJS;
    expect(await alerts.requestPermission(), isFalse);
    api['permission'] = 'default'.toJS;
    expect(await alerts.requestPermission(), isTrue);
    await send();
    final first = api['last'] as JSObject;
    expect(first['body'].dartify(), 'message');
    await send();
    expect(first['closed'].dartify(), isTrue);
    expect(first['onclick'], isNull);
    final second = api['last'] as JSObject;
    second.callMethod('onclick'.toJS, web.Event('click'));
    expect(clicks, 1);
    expect(second['closed'].dartify(), isTrue);
    await send();
    await alerts.dismiss('s');
    expect((api['last'] as JSObject)['closed'].dartify(), isTrue);
    await send();
    alerts.dispose();
    expect((api['last'] as JSObject)['onclick'], isNull);
  });
}
