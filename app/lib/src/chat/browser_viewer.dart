import '../product_layout.dart' show AppGap;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../action_roles.dart';
import '../core_client.dart';
import '../text_roles.dart';
import '../ui_policy.dart';
import '../widgets.dart';
import '../l10n/localization.dart';
import 'browser_input.dart';
import 'browser_stream.dart';

/// The page itself is the control surface: pointers, wheel and keyboard go
/// straight to it. Leaving this view never hands back control.
class BrowserViewer extends StatefulWidget {
  const BrowserViewer({
    required BrowserHelpRequest this.request,
    required this.id,
    required this.api,
    @visibleForTesting this.connect,
    super.key,
  }) : profile = null,
       addresses = const [],
       onClosed = null;
  const BrowserViewer.direct({required String this.profile, required this.api, super.key})
    : request = null,
      id = '',
      addresses = const [],
      onClosed = null,
      connect = null;

  /// Sign in to one approved profile. Opens the first address the server
  /// accepts. [onClosed] says whether a page was shown, once the session
  /// has closed and its sign-in could be saved.
  const BrowserViewer.signIn({
    required String this.profile,
    required this.addresses,
    required this.api,
    required WebSocketChannel? Function() this.connect,
    required void Function(bool shown) this.onClosed,
    super.key,
  }) : request = null,
       id = '';
  final List<String> addresses;
  final void Function(bool shown)? onClosed;
  final String? profile;
  final BrowserHelpRequest? request;
  final String id;
  final CoreApi api;
  final WebSocketChannel? Function()? connect;
  @override
  State<BrowserViewer> createState() => _BrowserViewerState();
}

class _BrowserViewerState extends State<BrowserViewer> with WidgetsBindingObserver {
  bool get _direct => widget.profile != null;
  bool get _signIn => widget.onClosed != null;
  int _opening = 0;
  bool _shown = false;
  final _address = TextEditingController();
  final _editing = FocusNode();
  bool _addressBlocked = false;
  bool _serviceWorkers = false;
  ({String id, String origin})? _popup;

  void _answerPopup(String id, bool open) {
    if (_popup?.id != id || _dialog != null || _returning || _link != BrowserLink.live) return;
    setState(() => _popup = null);
    _send('popup', {'id': id, 'open': open});
  }

  void _failedNavigation() {
    if (_signIn && _opening + 1 < widget.addresses.length) {
      _send('navigate', {'url': widget.addresses[++_opening]});
      return;
    }
    if (mounted) setState(() => _addressBlocked = true);
  }

  void _navigate() {
    if (_dialog != null || _link != BrowserLink.live || _returning || _signIn) return;
    var url = _address.text.trim();
    if (!RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:').hasMatch(url) ||
        RegExp(r'^[^:/?#]+:\d+(?:[/?#]|$)').hasMatch(url)) {
      url = 'https://$url';
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.authority.contains('@') ||
        RegExp(r'[\\\s\x00-\x1f\x7f]').hasMatch(url)) {
      _address.clear();
      _failedNavigation();
      return;
    }
    setState(() => _addressBlocked = false);
    _address.text = _direct ? _page.origin : '';
    _focus.requestFocus();
    _send('navigate', {'url': url});
  }

  final _surface = GlobalKey();
  final _focus = FocusNode(debugLabel: 'remote page');
  late final _text = BrowserTextInput(
    _send,
    onClosed: () {
      if (mounted) setState(() => _keyboard = false);
    },
  );
  late final BrowserStream _stream = BrowserStream(
    direct: _direct,
    onNavigationFailed: _failedNavigation,
    onServiceWorkers: (enabled) {
      if (mounted && !_signIn) setState(() => _serviceWorkers = enabled);
    },
    onPopup: (id, origin) {
      if (!mounted) return;
      setState(() => _popup = id == null || origin.isEmpty ? null : (id: id, origin: origin));
    },
    serverKey: widget.request?.publicKey ?? const [],
    origin: widget.request?.origin ?? '',
    connect:
        widget.connect ??
        () => _direct
            ? widget.api.directBrowserSocket(widget.profile!)
            : widget.api.browserSocket(widget.request!.conversation, widget.id),
    onLink: _onLink,
    onFrame: _onFrame,
    onPage: _onPage,
    onDialog: _onDialog,
    onRefused: () {
      if (!mounted) return;
      setState(() {
        _returning = false;
        _refused = true;
      });
    },
  );

  BrowserLink _link = BrowserLink.connecting;
  late BrowserPageState _page = BrowserPageState(origin: widget.request?.origin ?? '');
  ui.Image? _image;
  late final _frames = BrowserDecoder((image) {
    final old = _image;
    setState(() => _image = image);
    WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
  }, () => _send('ack'));
  bool _returning = false, _refused = false, _keyboard = false;
  Size? _remote, _pending;
  Timer? _resize;

  /// Phones and tablets get the site's touch layout. Touch and mouse input
  /// both work either way, whatever is plugged in.
  late bool _touchLayout;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _touchLayout = AppUiPolicy.of(context).touch;
  }

  final _fingers = <int, Offset>{};
  bool _gestureOver = false;
  Timer? _flush;
  Map<String, Object>? _move;
  String _moveType = '';
  Offset _wheel = Offset.zero, _wheelAt = Offset.zero, _lastDown = Offset.zero;
  DateTime _lastDownAt = DateTime(0);
  int _clicks = 0;
  String _button = 'none';
  Offset? _tap;
  Timer? _tapFade;
  DateTime _tappedAt = DateTime(0);
  bool _covered = false;
  Timer? _dismissed, _reveal, _reopen, _settling;
  bool _revived = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_syncKeyboard);
    WidgetsBinding.instance.addObserver(this);
    if (kIsWeb) unawaited(BrowserContextMenu.disableContextMenu());
  }

  @override
  void dispose() {
    if (kIsWeb) unawaited(BrowserContextMenu.enableContextMenu());
    WidgetsBinding.instance.removeObserver(this);
    for (final timer in [_resize, _flush, _tapFade, _dismissed, _reveal, _reopen, _settling]) {
      timer?.cancel();
    }
    _text.close();
    _frames.reset();
    final closed = _stream.close();
    if (widget.onClosed case final report?) {
      final shown = _shown;
      unawaited(closed.whenComplete(() => report(shown)));
    }
    _address.dispose();
    _editing.dispose();
    _focus.dispose();
    _image?.dispose();
    super.dispose();
  }

  /// Android hides its keyboard on Back or an app switch without telling the
  /// input connection. Switching fields can also uncover the page briefly.
  @override
  void didChangeMetrics() {
    if (!mounted || !_touchLayout) return;
    final covered = View.of(context).viewInsets.bottom > 0;
    if (covered == _covered) return;
    _covered = covered;
    _dismissed?.cancel();
    if (covered) _reveal?.cancel();
    if (covered || !_keyboard) return;
    _dismissed = Timer(const Duration(milliseconds: 400), () {
      if (!mounted || !_keyboard) return;
      // The previous field's keyboard finished closing after this one opened.
      if (_settling?.isActive ?? false) {
        _ensureShown();
        return;
      }
      setState(() => _keyboard = false);
      _syncKeyboard();
    });
  }

  void _send(String type, [Map<String, Object> fields = const {}]) => _stream.send(type, fields);

  BrowserDialog? _dialog;
  String _message = '';

  void _onDialog(BrowserDialog? dialog, String message) {
    if (!mounted) return;
    if (dialog != null) {
      _text.close();
      _keyboard = false;
      _fingers.clear();
      _tap = null;
      _move = null;
      _wheel = Offset.zero;
    }
    setState(() {
      _dialog = dialog;
      _message = dialog == null ? '' : message;
    });
  }

  void _onLink(BrowserLink link) {
    if (!mounted) return;
    if (link != BrowserLink.live && _dialog != null) _onDialog(null, '');
    if (link == _link) return;
    if (link != BrowserLink.live) _frames.reset();
    if (_direct && link != BrowserLink.live) {
      _image?.dispose();
      _image = null;
    }
    if (link == BrowserLink.ended) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _link = link;
      if (link != BrowserLink.live) {
        _popup = null;
        _serviceWorkers = false;
      }
      if (link != BrowserLink.live) _returning = false;
    });
    if (_signIn && link == BrowserLink.live) {
      // Every connection is a new, empty tab.
      _shown = true;
      _opening = 0;
      if (_dialog == null && widget.addresses.isNotEmpty) _send('navigate', {'url': widget.addresses.first});
    }
  }

  void _onFrame(BrowserFrame frame) => _frames.add(frame);

  void _onPage(BrowserPageState page) {
    if (!mounted) return;
    if (_page.origin != page.origin) {
      _addressBlocked = false;
      _popup = null;
      _refused = false;
    }
    if (_direct && !_editing.hasFocus && _page.origin != page.origin) _address.text = page.origin;
    // A tap that lands in another field asks for the keyboard again.
    final tapped = DateTime.now().difference(_tappedAt) < const Duration(seconds: 2);
    final focusChanged =
        page.editable != _page.editable || (tapped && page.editable && page.field != _page.field);
    setState(() {
      _page = page;
      if (_dialog == null && focusChanged && _touchLayout) _keyboard = page.editable;
    });
    _syncKeyboard();
  }

  /// A desktop keyboard always types into the page. A phone keyboard appears
  /// for text fields, or when asked for (fields inside embedded frames).
  void _syncKeyboard() {
    if (!mounted) return;
    final before = _text.attached;
    if (_dialog == null && _focus.hasFocus && (_keyboard || !_touchLayout)) {
      final opened = _text.open(View.of(context).viewId, multiline: _page.multiline, private: _page.private);
      if (opened && _covered) {
        _settling?.cancel();
        _settling = Timer(const Duration(milliseconds: 1200), () {});
      }
      WidgetsBinding.instance.addPostFrameCallback((_) => _placeInput());
      _ensureShown();
    } else if (_text.attached) {
      _text.close();
    }
    if (_text.attached != before) setState(() {});
  }

  /// Android can believe its keyboard is already open and ignore the request.
  /// Hiding it first clears that. Once per tap: a physical keyboard never
  /// covers the page.
  void _ensureShown() {
    if (!_touchLayout || _covered || _revived || (_reveal?.isActive ?? false)) return;
    _reveal = Timer(const Duration(milliseconds: 2500), () {
      if (!mounted || _covered || !_keyboard || !_text.attached || _text.composing) return;
      _revived = true;
      _text.close();
      // Separate from the wait: a late keyboard must not cancel reopening.
      _reopen = Timer(const Duration(milliseconds: 150), () {
        if (mounted) _syncKeyboard();
      });
    });
  }

  void _placeInput() {
    if (!mounted) return;
    final box = _surface.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final (top, bottom) = _page.field ?? (0.0, 0.0);
    final y = top * box.size.height;
    _text.place(
      box.size,
      box.getTransformTo(null),
      Rect.fromLTRB(0, y, 1, math.max(y + 1, bottom * box.size.height)),
    );
  }

  void _toggleKeyboard() {
    setState(() => _keyboard = !_keyboard);
    _focus.requestFocus();
    // In this gesture: iOS browsers refuse to show a keyboard any later.
    _syncKeyboard();
  }

  void _fit(Size size) {
    if (size == _remote || size == _pending || size.isEmpty) return;
    _pending = size;
    _resize?.cancel();
    _resize = Timer(_remote == null ? Duration.zero : const Duration(milliseconds: 160), () {
      if (!mounted) return;
      _remote = _pending;
      _stream.resize(
        size.width.round(),
        size.height.round(),
        MediaQuery.devicePixelRatioOf(context),
        touch: _touchLayout,
      );
    });
  }

  // Pointer input --------------------------------------------------------

  (double, double) _at(Offset p) {
    final size = (_surface.currentContext!.findRenderObject()! as RenderBox).size;
    return ((p.dx / size.width).clamp(0.0, 1.0), (p.dy / size.height).clamp(0.0, 1.0));
  }

  int get _modifiers {
    final keys = HardwareKeyboard.instance;
    return (keys.isAltPressed ? 1 : 0) |
        (keys.isControlPressed || keys.isMetaPressed ? 2 : 0) |
        (keys.isShiftPressed ? 8 : 0);
  }

  /// At most one movement per display frame; anything else flushes it first.
  void _queueMove(String type, Map<String, Object> fields) {
    if (_moveType != type) _flushMove();
    _moveType = type;
    _move = fields;
    _flush ??= Timer(const Duration(milliseconds: 16), _flushMove);
  }

  void _flushMove() {
    _flush?.cancel();
    _flush = null;
    final move = _move;
    _move = null;
    if (move != null) _send(_moveType, move);
    if (_wheel != Offset.zero) {
      final (x, y) = _at(_wheelAt);
      _send('wheel', {'x': x, 'y': y, 'dx': _wheel.dx, 'dy': _wheel.dy, 'modifiers': _modifiers});
      _wheel = Offset.zero;
    }
  }

  Map<String, Object> _touch(String phase, [Iterable<Offset> points = const []]) => {
    'phase': phase,
    'points': [
      for (final p in points) [_at(p).$1, _at(p).$2],
    ],
  };

  Map<String, Object> _mouse(String phase, Offset p) {
    final (x, y) = _at(p);
    return {'phase': phase, 'x': x, 'y': y, 'button': _button, 'clicks': _clicks, 'modifiers': _modifiers};
  }

  void _down(PointerDownEvent e) {
    if (_refused) setState(() => _refused = false);
    _focus.requestFocus();
    if (!_touchLayout && !_text.attached) _syncKeyboard();
    _text.reset();
    _flushMove();
    if (e.kind == PointerDeviceKind.touch) {
      if (_gestureOver) return;
      _fingers[e.pointer] = e.localPosition;
      _send('touch', _touch('down', _fingers.values));
      // Answer the tap here, before the page can.
      _tapFade?.cancel();
      setState(() => _tap = _fingers.length == 1 ? e.localPosition : null);
      return;
    }
    final again =
        DateTime.now().difference(_lastDownAt) < kDoubleTapTimeout &&
        (e.localPosition - _lastDown).distance < kTouchSlop / 3;
    _clicks = again ? _clicks % 3 + 1 : 1;
    _lastDownAt = DateTime.now();
    _lastDown = e.localPosition;
    _button = switch (e.buttons) {
      kSecondaryButton => 'right',
      kMiddleMouseButton => 'middle',
      _ => 'left',
    };
    _send('pointer', _mouse('down', e.localPosition));
  }

  void _moved(PointerMoveEvent e) {
    if (e.kind != PointerDeviceKind.touch) return _queueMove('pointer', _mouse('move', e.localPosition));
    if (!_fingers.containsKey(e.pointer)) return;
    _fingers[e.pointer] = e.localPosition;
    if (_gestureOver) return;
    if (_tap != null && (e.localPosition - _tap!).distance > kTouchSlop) setState(() => _tap = null);
    _queueMove('touch', _touch('move', _fingers.values));
  }

  void _up(PointerEvent e, String phase) {
    _flushMove();
    if (e.kind == PointerDeviceKind.touch) {
      final known = _fingers.remove(e.pointer) != null;
      _tappedAt = phase == 'up' && _tap != null ? DateTime.now() : DateTime(0);
      if (phase == 'up' && _tap != null) {
        _revived = false;
        if (_keyboard && !_covered) _ensureShown();
      }
      // Tapping the focused field again reopens a dismissed keyboard.
      if (_page.field case (final top, final bottom) when _tap != null && _touchLayout && !_keyboard) {
        final (_, y) = _at(e.localPosition);
        if (phase == 'up' && y >= top && y <= bottom) _toggleKeyboard();
      }
      // The first lifted finger ends a pinch; the rest are ignored until all lift.
      if (known && !_gestureOver) _send('touch', _touch(phase));
      _gestureOver = _fingers.isNotEmpty;
      _tapFade?.cancel();
      _tapFade = Timer(const Duration(milliseconds: 120), () {
        if (mounted) setState(() => _tap = null);
      });
      return;
    }
    _send('pointer', _mouse(phase, e.localPosition));
    _button = 'none';
  }

  void _scroll(Offset at, Offset delta) {
    _wheelAt = at;
    _wheel += delta;
    _flush ??= Timer(const Duration(milliseconds: 16), _flushMove);
  }

  // Keyboard input -------------------------------------------------------

  static final _named = {
    LogicalKeyboardKey.enter: 'Enter',
    LogicalKeyboardKey.numpadEnter: 'Enter',
    LogicalKeyboardKey.tab: 'Tab',
    LogicalKeyboardKey.escape: 'Escape',
    LogicalKeyboardKey.backspace: 'Backspace',
    LogicalKeyboardKey.delete: 'Delete',
    LogicalKeyboardKey.home: 'Home',
    LogicalKeyboardKey.end: 'End',
    LogicalKeyboardKey.pageUp: 'PageUp',
    LogicalKeyboardKey.pageDown: 'PageDown',
    LogicalKeyboardKey.arrowLeft: 'ArrowLeft',
    LogicalKeyboardKey.arrowUp: 'ArrowUp',
    LogicalKeyboardKey.arrowRight: 'ArrowRight',
    LogicalKeyboardKey.arrowDown: 'ArrowDown',
  };
  static final _shortcuts = {
    LogicalKeyboardKey.keyA: 'a',
    LogicalKeyboardKey.keyB: 'b',
    LogicalKeyboardKey.keyI: 'i',
    LogicalKeyboardKey.keyU: 'u',
    LogicalKeyboardKey.keyY: 'y',
    LogicalKeyboardKey.keyZ: 'z',
  };

  KeyEventResult _key(FocusNode _, KeyEvent event) {
    // The platform keyboard types characters and owns keys during composition.
    const typed = KeyEventResult.skipRemainingHandlers;
    if (event is KeyUpEvent || _text.composing) return typed;
    final keys = HardwareKeyboard.instance;
    final command = keys.isControlPressed || keys.isMetaPressed;
    if (command && event.logicalKey == LogicalKeyboardKey.keyV) {
      // Browsers paste into the text element without a permission prompt.
      if (kIsWeb) return typed;
      unawaited(
        Clipboard.getData(Clipboard.kTextPlain).then((data) {
          if (mounted && data?.text != null) _text.paste(data!.text!);
        }),
      );
      return KeyEventResult.handled;
    }
    var name = _named[event.logicalKey] ?? (command ? _shortcuts[event.logicalKey] : null);
    if (name == null && !_page.editable && event.logicalKey == LogicalKeyboardKey.space) name = 'Space';
    if (name == null) return typed;
    _press(name, _modifiers);
    return KeyEventResult.handled;
  }

  void _press(String key, [int modifiers = 0]) {
    _text.reset();
    _send('key', {'key': key, 'modifiers': modifiers});
  }

  // View -----------------------------------------------------------------

  MouseCursor get _cursor => switch (_page.cursor) {
    'pointer' => SystemMouseCursors.click,
    'text' || 'vertical-text' => SystemMouseCursors.text,
    'grab' => SystemMouseCursors.grab,
    'grabbing' => SystemMouseCursors.grabbing,
    'move' || 'all-scroll' => SystemMouseCursors.move,
    'crosshair' => SystemMouseCursors.precise,
    'not-allowed' || 'no-drop' => SystemMouseCursors.forbidden,
    'wait' => SystemMouseCursors.wait,
    'progress' => SystemMouseCursors.progress,
    'help' => SystemMouseCursors.help,
    'col-resize' || 'ew-resize' || 'e-resize' || 'w-resize' => SystemMouseCursors.resizeLeftRight,
    'row-resize' || 'ns-resize' || 'n-resize' || 's-resize' => SystemMouseCursors.resizeUpDown,
    _ => SystemMouseCursors.basic,
  };

  Widget _pageView(BuildContext context, BoxConstraints c) {
    final width = c.maxWidth;
    // An open keyboard covers the page; it must not reflow it.
    final covered = _touchLayout && _keyboard && _remote != null && _remote!.width == width;
    final height = covered ? math.max(_remote!.height, c.maxHeight) : c.maxHeight;
    if (!covered) _fit(Size(width, height));
    final hidden = height - c.maxHeight;
    final lift = covered && hidden > 0 && _page.field != null
        ? (_page.field!.$2 * height + AppGap.of(context).group - c.maxHeight).clamp(0.0, hidden)
        : 0.0;
    return ClipRect(
      child: CustomSingleChildLayout(
        delegate: _PageLayout(Size(width, height), lift),
        child: Focus(
          focusNode: _focus,
          // The text node below carries focus for assistive technology.
          includeSemantics: false,
          autofocus: true,
          onKeyEvent: _key,
          child: Semantics(
            // The text node carries the name while the page takes typing.
            label: _text.attached ? null : context.l10n.browserLiveBrowserPage,
            image: !_text.attached,
            child: MouseRegion(
              cursor: _cursor,
              child: Listener(
                key: _surface,
                behavior: HitTestBehavior.opaque,
                onPointerDown: _down,
                onPointerMove: _moved,
                onPointerUp: (e) => _up(e, 'up'),
                onPointerCancel: (e) => _up(e, 'cancel'),
                onPointerHover: (e) => _queueMove('pointer', _mouse('move', e.localPosition)),
                onPointerSignal: (e) {
                  if (e is PointerScrollEvent) _scroll(e.localPosition, e.scrollDelta);
                },
                onPointerPanZoomUpdate: (e) => _scroll(e.localPosition, -e.localPanDelta),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    CustomPaint(
                      painter: _PagePainter(
                        _image,
                        live: _link == BrowserLink.live,
                        tap: _tap,
                        ink: context.tinyrackTheme.primary,
                        veil: context.tinyrackTheme.scrim,
                      ),
                    ),
                    // With accessibility on, web browsers deliver typing only
                    // to a focused text node. Its kind is fixed at creation.
                    if (_text.attached)
                      Semantics(
                        key: ValueKey((_page.multiline, _page.private)),
                        container: true,
                        textField: true,
                        enabled: true,
                        focusable: true,
                        focused: true,
                        multiline: _page.multiline,
                        obscured: _page.private,
                        label: context.l10n.browserLiveBrowserPage,
                        onFocus: _focus.requestFocus,
                        child: const SizedBox.expand(),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Before the first picture the status is the content. Later it is a banner
  /// over the page the user was looking at.
  Widget? _status(BuildContext context) {
    final l = context.l10n;
    final (message, icon, action) = switch (_link) {
      BrowserLink.connecting => (
        _image == null ? l.browserConnectingToTheBrowser : l.browserReconnecting,
        null,
        null,
      ),
      BrowserLink.elsewhere => (l.browserOpenElsewhere, LucideIcons.monitorSmartphone, l.browserUseHere),
      BrowserLink.failed => (
        _signIn
            ? l.capsuleSignInUnavailable
            : _direct
            ? l.directBrowserUnavailable
            : l.browserCouldNotReadTheProtectedPage,
        LucideIcons.wifiOff,
        l.routerRetry,
      ),
      _ when _refused => (l.browserFinishPrivate, LucideIcons.lock, null),
      _ => (null, null, null),
    };
    if (message == null) return null;
    final glyph = icon == null ? const TRSpinner(variant: TRSpinnerVariant.muted) : Icon(icon);
    final button = action == null
        ? null
        : TRButton(
            appearance: _image == null ? AppAction.retry : AppAction.submit,
            onPressed: _stream.retry,
            child: Text(action),
          );
    if (_image == null && _link != BrowserLink.live) {
      return Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(AppGap.of(context).surface),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: AppGap.of(context).section,
            children: [
              IconTheme.merge(
                data: IconThemeData(color: context.tinyrackTheme.textMuted),
                child: glyph,
              ),
              Text(message, textAlign: TextAlign.center),
              ?button,
            ],
          ),
        ),
      );
    }
    return Align(
      alignment: Alignment.topCenter,
      child: SingleChildScrollView(
        padding: EdgeInsets.all(AppGap.of(context).group),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: TRMeasurements.overlayWidthMd),
          child: TRAlert(
            variant: _link == BrowserLink.connecting ? TRStatusVariant.neutral : TRStatusVariant.warning,
            icon: glyph,
            title: Text(_link == BrowserLink.live ? l.browserPrivateTitle : message),
            description: _link == BrowserLink.live ? Text(message) : null,
            actions: [
              ?button,
              if (_link == BrowserLink.live && _refused)
                TRButton(
                  appearance: AppAction.cancel,
                  onPressed: () => setState(() => _refused = false),
                  child: Text(l.requestDismiss),
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _return() {
    _text.reset();
    setState(() {
      _returning = true;
      _refused = false;
    });
    _send('return');
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final dialog = _dialog;
    final popup = _popup;
    final ready = dialog == null && _link == BrowserLink.live && !_returning;
    Widget command(String label, IconData icon, VoidCallback action, {bool enabled = true}) => TRIconButton(
      appearance: AppAction.auxiliary,
      label: label,
      icon: Icon(icon),
      onPressed: ready && enabled ? action : null,
    );
    final address = TRTextField(
      controller: _address,
      focusNode: _editing,
      enabled: ready,
      placeholder: l.directBrowserAddress,
      keyboardType: TextInputType.url,
      textInputAction: TextInputAction.go,
      invalid: _addressBlocked,
      onChanged: (_) {
        if (_addressBlocked) setState(() => _addressBlocked = false);
      },
      onSubmitted: (_) => _navigate(),
    );
    final travel = [
      (l.browserBack, LucideIcons.arrowLeft, () => _send('back')),
      (l.browserForward, LucideIcons.arrowRight, () => _send('forward')),
      (l.browserRefreshPage, LucideIcons.rotateCw, () => _send('reload')),
    ];
    return TRSurface.page(
      child: SafeArea(
        child: LayoutBuilder(
          builder: (context, box) {
            // Thumbs reach the bottom rail; a wide window keeps that height for the page.
            final rail =
                _touchLayout || TRAdaptiveWidthClass.fromWidth(box.maxWidth) == TRAdaptiveWidthClass.compact;
            return TRViewerFrame(
              header: TRPaneHeader.standard(
                leading: TRPaneLeading.icon(
                  label: _direct ? l.directBrowserClose : l.browserCloseViewerAndStayPaused,
                  icon: LucideIcons.x,
                  onPressed: _returning ? null : () => Navigator.of(context).pop(),
                ),
                title: TRPaneTitle.custom(_direct && !_signIn ? address : BrowserSite(_page.origin)),
                paneActions: [
                  if (!rail)
                    for (final (label, icon, action) in travel)
                      TRPaneAction(
                        iconOnly: true,
                        label: label,
                        icon: icon,
                        onPressed: ready ? action : null,
                      ),
                  if (_signIn)
                    TRPaneAction(
                      label: l.capsuleSignInDone,
                      intent: AppAction.commit,
                      onPressed: ready ? () => Navigator.of(context).pop() : null,
                    )
                  else if (_direct)
                    TRPaneAction(
                      iconOnly: true,
                      label: l.directBrowserGo,
                      icon: LucideIcons.arrowRight,
                      onPressed: ready ? _navigate : null,
                    )
                  else
                    TRPaneAction(
                      label: l.browserReturnControl,
                      intent: AppAction.commit,
                      loading: _returning,
                      onPressed: ready ? _return : null,
                    ),
                ],
              ),
              body: dialog != null
                  ? _SiteDialog(
                      key: ObjectKey(dialog),
                      dialog: dialog,
                      message: _message,
                      answer: _stream.answer,
                    )
                  : Column(
                      children: [
                        if (_direct && !_signIn)
                          Padding(
                            padding: EdgeInsets.all(AppGap.of(context).inline),
                            child: Row(
                              spacing: AppGap.of(context).inline,
                              children: [
                                Flexible(child: Text(l.browserServiceWorkers)),
                                TRSwitch(
                                  checked: _serviceWorkers,
                                  disabled: !ready,
                                  semanticLabel: l.browserServiceWorkers,
                                  onCheckedChange: (enabled) =>
                                      _send('service_workers', {'enabled': enabled}),
                                ),
                              ],
                            ),
                          ),
                        if (!_direct)
                          Padding(
                            padding: EdgeInsets.all(AppGap.of(context).inline),
                            child: Row(
                              spacing: AppGap.of(context).inline,
                              children: [
                                Expanded(child: address),
                                command(l.directBrowserGo, LucideIcons.arrowRight, _navigate),
                              ],
                            ),
                          ),
                        Expanded(
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              LayoutBuilder(builder: _pageView),
                              if (popup != null && ready && !_refused && !_addressBlocked)
                                Align(
                                  alignment: Alignment.topCenter,
                                  child: SingleChildScrollView(
                                    padding: EdgeInsets.all(AppGap.of(context).group),
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxWidth: TRMeasurements.overlayWidthMd,
                                      ),
                                      child: TRAlert(
                                        variant: TRStatusVariant.neutral,
                                        title: Text(l.browserOpenHere),
                                        description: Text(popup.origin, textDirection: TextDirection.ltr),
                                        actions: [
                                          TRButton(
                                            appearance: AppAction.cancel,
                                            onPressed: () => _answerPopup(popup.id, false),
                                            child: Text(l.requestDismiss),
                                          ),
                                          TRButton(
                                            intent: AppAction.commit,
                                            onPressed: () => _answerPopup(popup.id, true),
                                            child: Text(l.browserOpenLink),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ?_status(context),
                              if (_addressBlocked && !_refused)
                                Align(
                                  alignment: Alignment.topCenter,
                                  child: Padding(
                                    padding: EdgeInsets.all(AppGap.of(context).group),
                                    child: InlineError(l.directBrowserBlocked),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
              // Every command keeps its place; one that cannot run is disabled.
              toolbar: !rail
                  ? null
                  : TRViewerToolbar(
                      semanticLabel: l.browserTools,
                      leading: [for (final (label, icon, action) in travel) command(label, icon, action)],
                      trailing: [
                        if (_touchLayout) ...[
                          command(
                            l.browserPreviousField,
                            LucideIcons.chevronUp,
                            () => _press('Tab', 8),
                            enabled: _keyboard,
                          ),
                          command(
                            l.browserNextField,
                            LucideIcons.chevronDown,
                            () => _press('Tab'),
                            enabled: _keyboard,
                          ),
                          command(
                            _keyboard ? l.browserHideKeyboard : l.browserKeyboard,
                            _keyboard ? LucideIcons.keyboardOff : LucideIcons.keyboard,
                            _toggleKeyboard,
                          ),
                        ],
                      ],
                    ),
            );
          },
        ),
      ),
    );
  }
}

/// Replaces the remote surface (including its keyboard and semantics).
/// A different dialog instance always starts with a fresh, empty controller.
class _SiteDialog extends StatefulWidget {
  const _SiteDialog({required this.dialog, required this.message, required this.answer, super.key});
  final BrowserDialog dialog;
  final String message;
  final void Function(BrowserDialog, bool, String) answer;

  @override
  State<_SiteDialog> createState() => _SiteDialogState();
}

class _SiteDialogState extends State<_SiteDialog> {
  final _input = TextEditingController();
  bool _sent = false, _tooLong = false;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _reply(bool accept) {
    if (_sent || !mounted) return;
    // The hub ignores responses exceeding its UTF-8 limit. Never truncate.
    if (accept && (_input.text.length > 8192 || utf8.encode(_input.text).length > 8192)) {
      setState(() => _tooLong = true);
      return;
    }
    setState(() => _sent = true);
    final value = _input.text;
    _input.clear();
    widget.answer(widget.dialog, accept, value);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final kind = widget.dialog.kind;
    final (title, cancel, accept) = switch (kind) {
      BrowserDialogKind.alert => (l.browserDialogAlert, l.requestDismiss, null),
      BrowserDialogKind.confirm => (l.browserDialogConfirm, l.commonCancel, l.browserDialogOK),
      BrowserDialogKind.prompt => (l.browserDialogPrompt, l.commonCancel, l.requestSend),
      BrowserDialogKind.beforeunload => (
        l.browserDialogLeaveTitle,
        l.browserDialogStay,
        l.browserDialogLeave,
      ),
    };
    return Center(
      child: SingleChildScrollView(
        padding: EdgeInsets.all(AppGap.of(context).surface),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: TRMeasurements.overlayWidthMd),
          child: TRCard(
            padding: TRCardPadding.lg,
            child: TRFlowColumn.group(
              children: [
                TRFlowColumn.related(
                  children: [
                    AppText.dialogTitle(title),
                    Text(widget.dialog.origin, textDirection: TextDirection.ltr),
                  ],
                ),
                if (widget.message.isNotEmpty)
                  TRAlert(
                    title: Text(l.browserDialogMessage),
                    description: Text(widget.message, maxLines: 8, overflow: TextOverflow.ellipsis),
                  ),
                if (kind == BrowserDialogKind.beforeunload) AppText.warning(l.browserDialogLeaveRisk),
                if (kind == BrowserDialogKind.prompt)
                  AutofillGroup(
                    onDisposeAction: AutofillContextAction.cancel,
                    child: TRTextField(
                      controller: _input,
                      enabled: !_sent,
                      obscureText: true,
                      label: l.browserDialogResponse,
                      helperText: l.browserDialogPrivate,
                      errorText: _tooLong ? l.browserDialogTooLong : null,
                      onChanged: (_) {
                        if (_tooLong) setState(() => _tooLong = false);
                      },
                    ),
                  ),
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: AppGap.of(context).action,
                  runSpacing: AppGap.of(context).action,
                  children: [
                    TRButton(
                      appearance: accept == null ? AppAction.submit : AppAction.cancel,
                      onPressed: _sent ? null : () => _reply(false),
                      child: Text(cancel),
                    ),
                    if (accept != null)
                      TRButton(
                        intent: kind == BrowserDialogKind.beforeunload
                            ? AppAction.destructive
                            : AppAction.commit,
                        onPressed: _sent ? null : () => _reply(true),
                        child: Text(accept),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The site on one line. A long host loses its first labels, never the domain
/// that identifies it. The scheme stays visible when it is not secure.
class BrowserSite extends StatelessWidget {
  const BrowserSite(this.origin, {super.key});
  final String origin;
  @override
  Widget build(BuildContext context) {
    if (origin.isEmpty) return Text(context.l10n.browserEmpty, overflow: TextOverflow.ellipsis);
    final site = origin.replaceFirst('https://', '');
    return LayoutBuilder(
      builder: (context, box) {
        final style = DefaultTextStyle.of(context).style;
        bool fits(String text) {
          final painter = TextPainter(
            text: TextSpan(text: text, style: style),
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
            maxLines: 1,
          )..layout();
          final width = painter.width;
          painter.dispose();
          return width <= box.maxWidth;
        }

        var shown = site;
        final scheme = site.startsWith('http://') ? 'http://' : '';
        var labels = site.substring(scheme.length).split('.');
        while (labels.length > 2 && !fits(shown)) {
          labels = labels.sublist(1);
          shown = '$scheme…${labels.join('.')}';
        }
        // A narrow title can still clip a two-label host or a port. Keep
        // its suffix visible and expose the full origin on hover/long press.
        if (!fits(shown)) {
          final host = site.substring(scheme.length);
          var low = 0, high = host.length;
          while (low < high) {
            final mid = (low + high) ~/ 2;
            if (fits('$scheme…${host.substring(mid)}')) {
              high = mid;
            } else {
              low = mid + 1;
            }
          }
          shown = '$scheme…${host.substring(low)}';
        }
        final title = Text(shown, semanticsLabel: origin, maxLines: 1, overflow: TextOverflow.ellipsis);
        return TRTooltip(message: origin, child: title);
      },
    );
  }
}

/// Keeps the remote page at its own size while a keyboard covers part of it.
class _PageLayout extends SingleChildLayoutDelegate {
  const _PageLayout(this.size, this.lift);
  final Size size;
  final double lift;
  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => BoxConstraints.tight(size);
  @override
  Offset getPositionForChild(Size outer, Size child) => Offset(0, -lift);
  @override
  bool shouldRelayout(_PageLayout old) => old.size != size || old.lift != lift;
}

/// The remote picture, faded while it is out of date, and the local tap mark.
class _PagePainter extends CustomPainter {
  const _PagePainter(
    this.image, {
    required this.live,
    required this.tap,
    required this.ink,
    required this.veil,
  });
  final ui.Image? image;
  final bool live;
  final Offset? tap;
  final Color ink, veil;
  @override
  void paint(Canvas canvas, Size size) {
    if (image case final ui.Image image) {
      canvas.drawImageRect(
        image,
        Offset.zero & Size(image.width.toDouble(), image.height.toDouble()),
        Offset.zero & size,
        Paint()..filterQuality = FilterQuality.medium,
      );
      if (!live) canvas.drawRect(Offset.zero & size, Paint()..color = veil);
    }
    if (tap case final Offset tap) {
      canvas.drawCircle(tap, kTouchSlop, Paint()..color = ink.withValues(alpha: .25));
    }
  }

  @override
  bool shouldRepaint(_PagePainter old) =>
      old.image != image || old.live != live || old.tap != tap || old.ink != ink || old.veil != veil;
}

/// One decode in progress, one replaceable frame. A previous connection's
/// decode must neither paint nor grant credit to its replacement.
class BrowserDecoder {
  BrowserDecoder(this.paint, this.ack);
  final void Function(ui.Image) paint;
  final VoidCallback ack;
  BrowserFrame? _waiting;
  bool _decoding = false;
  int _generation = 0;
  void reset() {
    _generation++;
    _waiting = null;
  }

  void add(BrowserFrame frame) {
    if (_waiting != null) ack();
    _waiting = frame;
    if (!_decoding) unawaited(_decode());
  }

  Future<void> _decode() async {
    _decoding = true;
    while (_waiting != null) {
      final generation = _generation;
      final frame = _waiting!;
      _waiting = null;
      ui.Codec? codec;
      try {
        codec = await ui.instantiateImageCodec(frame.jpeg);
        final image = (await codec.getNextFrame()).image;
        if (generation == _generation) {
          paint(image);
        } else {
          image.dispose();
        }
      } catch (_) {
        // A damaged picture is replaced by the next one.
      } finally {
        codec?.dispose();
        if (generation == _generation) ack();
      }
    }
    _decoding = false;
  }
}
