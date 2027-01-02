export 'capsule_browser_stub.dart'
    if (dart.library.io) 'capsule_browser_native.dart'
    if (dart.library.js_interop) 'capsule_browser_web.dart';
