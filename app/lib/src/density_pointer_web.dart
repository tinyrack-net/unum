import 'package:web/web.dart' as web;

// Sample once per page. Connecting a mouse must not resize an open form.
final bool? coarsePointer = web.window.matchMedia('(pointer: coarse)').matches
    ? true
    : web.window.matchMedia('(pointer: fine)').matches
    ? false
    : null;
