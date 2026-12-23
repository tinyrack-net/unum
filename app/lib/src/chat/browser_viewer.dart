import 'dart:async';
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
import '../l10n/localization.dart';
import 'browser_input.dart';
import 'browser_stream.dart';

/// The page itself is the control surface: pointers, wheel and keyboard go
/// straight to it. Leaving this view never hands back control.
class BrowserViewer extends StatefulWidget {
  const BrowserViewer({
    required this.request,
    required this.id,
    required this.api,
    @visibleForTesting this.connect,
    super.key,
  });
  final BrowserHelpRequest request;
  final String id;
  final CoreApi api;
  final WebSocketChannel? Function()? connect;
  @override
  State<BrowserViewer> createState() => _BrowserViewerState();
}

class _BrowserViewerState extends State<BrowserViewer> with WidgetsBindingObserver {
  final _surface = GlobalKey();
  final _focus = FocusNode(debugLabel: 'remote page');
  late final _text = BrowserTextInput(
    _send,
    onClosed: () {
      if (mounted) setState(() => _keyboard = false);
    },
  );
  late final BrowserStream _stream = BrowserStream(
    serverKey: widget.request.publicKey,
    origin: widget.request.origin,
    connect: widget.connect ?? () => widget.api.browserSocket(widget.request.conversation, widget.id),
    onLink: _onLink,
    onFrame: _onFrame,
    onPage: _onPage,
    onRefused: () {
      if (!mounted) return;
      setState(() {
        _returning = false;
        _refused = true;
      });
    },
  );

  BrowserLink _link = BrowserLink.connecting;
  late BrowserPageState _page = BrowserPageState(origin: widget.request.origin);
  ui.Image? _image;
  BrowserFrame? _waiting;
  bool _decoding = false, _returning = false, _refused = false, _keyboard = false;
  Size? _remote, _pending;
  Timer? _resize;

  /// Phones and tablets get the site's touch layout. Touch and mouse input
  /// both work either way, whatever is plugged in.
  final bool _touchLayout =
      defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS;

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
    _stream.close();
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

  void _onLink(BrowserLink link) {
    if (!mounted || link == _link) return;
    if (link == BrowserLink.ended) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _link = link;
      if (link != BrowserLink.live) _returning = false;
    });
  }

  void _onFrame(BrowserFrame frame) {
    // Skip to the newest picture when decoding falls behind.
    if (_waiting != null) _send('ack');
    _waiting = frame;
    if (!_decoding) unawaited(_decode());
  }

  Future<void> _decode() async {
    _decoding = true;
    while (_waiting != null && mounted) {
      final frame = _waiting!;
      _waiting = null;
      try {
        final codec = await ui.instantiateImageCodec(frame.jpeg);
        final image = (await codec.getNextFrame()).image;
        codec.dispose();
        if (!mounted) {
          image.dispose();
          return;
        }
        final old = _image;
        setState(() => _image = image);
        // The current scene may still hold the old picture until it repaints.
        WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
      } catch (_) {
        // A damaged picture is replaced by the next one.
      }
      _send('ack');
    }
    _decoding = false;
  }

  void _onPage(BrowserPageState page) {
    if (!mounted) return;
    // A tap that lands in another field asks for the keyboard again.
    final tapped = DateTime.now().difference(_tappedAt) < const Duration(seconds: 2);
    final focusChanged =
        page.editable != _page.editable || (tapped && page.editable && page.field != _page.field);
    setState(() {
      _page = page;
      if (focusChanged && _touchLayout) _keyboard = page.editable;
    });
    _syncKeyboard();
  }

  /// A desktop keyboard always types into the page. A phone keyboard appears
  /// for text fields, or when asked for (fields inside embedded frames).
  void _syncKeyboard() {
    if (!mounted) return;
    final before = _text.attached;
    if (_focus.hasFocus && (_keyboard || !_touchLayout)) {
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
        ? (_page.field!.$2 * height + TRLayoutGap.group - c.maxHeight).clamp(0.0, hidden)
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

  Widget? _notice(BuildContext context) {
    final l = context.l10n;
    final (message, action) = switch (_link) {
      BrowserLink.live || BrowserLink.ended => (null, null),
      BrowserLink.connecting => (
        _image == null ? l.browserConnectingToTheBrowser : l.browserReconnecting,
        null,
      ),
      BrowserLink.elsewhere => (l.browserOpenElsewhere, l.browserUseHere),
      BrowserLink.failed => (l.browserCouldNotReadTheProtectedPage, l.browserRefreshPage),
    };
    if (message == null) return null;
    return Center(
      child: TRSurface(
        child: Padding(
          padding: const EdgeInsets.all(TRLayoutGap.group),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: TRLayoutGap.inline,
            children: [
              TRText(message),
              if (action != null) TRButton(onPressed: _stream.retry, child: Text(action)),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final ready = _link == BrowserLink.live && !_returning;
    Widget button(String label, IconData icon, VoidCallback action) => TRIconButton(
      appearance: AppAction.auxiliary,
      label: label,
      icon: Icon(icon),
      onPressed: ready ? action : null,
    );
    final travel = [
      button(l.browserBack, LucideIcons.arrowLeft, () => _send('back')),
      button(l.browserForward, LucideIcons.arrowRight, () => _send('forward')),
      button(l.browserRefreshPage, LucideIcons.rotateCw, () => _send('reload')),
    ];
    return TRSurface.page(
      child: SafeArea(
        child: LayoutBuilder(
          builder: (context, outer) {
            final compact =
                _touchLayout ||
                TRAdaptiveWidthClass.fromWidth(outer.maxWidth) == TRAdaptiveWidthClass.compact;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.all(TRLayoutGap.inline),
                  child: Row(
                    spacing: TRLayoutGap.toolbar,
                    children: [
                      TRIconButton(
                        appearance: AppAction.auxiliary,
                        label: l.browserCloseViewerAndStayPaused,
                        icon: const Icon(LucideIcons.x),
                        onPressed: _returning ? null : () => Navigator.of(context).pop(),
                      ),
                      if (!compact) ...travel,
                      Icon(
                        _page.origin.startsWith('https:') ? LucideIcons.lock : LucideIcons.globe,
                        size: TRLayoutGap.group,
                      ),
                      Expanded(
                        child: TRText(
                          _page.origin.replaceFirst('https://', ''),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      TRButton(
                        intent: AppAction.commit,
                        loading: _returning,
                        onPressed: ready
                            ? () {
                                _text.reset();
                                setState(() {
                                  _returning = true;
                                  _refused = false;
                                });
                                _send('return');
                              }
                            : null,
                        child: Text(l.browserReturnControl),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      LayoutBuilder(builder: _pageView),
                      ?_notice(context),
                      if (_refused)
                        Align(
                          alignment: Alignment.topCenter,
                          child: Padding(
                            padding: const EdgeInsets.all(TRLayoutGap.group),
                            child: TRAlert(
                              variant: TRStatusVariant.warning,
                              title: Text(l.browserFinishPrivate),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (compact)
                  Padding(
                    padding: const EdgeInsets.all(TRLayoutGap.toolbar),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        if (_touchLayout && _keyboard) ...[
                          button(l.browserPreviousField, LucideIcons.chevronUp, () => _press('Tab', 8)),
                          button(l.browserNextField, LucideIcons.chevronDown, () => _press('Tab')),
                        ] else
                          ...travel,
                        if (_touchLayout)
                          button(
                            _keyboard ? l.browserHideKeyboard : l.browserKeyboard,
                            _keyboard ? LucideIcons.keyboardOff : LucideIcons.keyboard,
                            _toggleKeyboard,
                          ),
                      ],
                    ),
                  ),
              ],
            );
          },
        ),
      ),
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
