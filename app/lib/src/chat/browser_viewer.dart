import '../action_roles.dart';
import '../widgets.dart' show ErrorAlert;

import 'package:unum_app/src/l10n/localization.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pinenacl/x25519.dart' as nacl;
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../text_roles.dart';

/// A single page, not a remote desktop. Leaving this view never hands back control.
class BrowserViewer extends StatefulWidget {
  const BrowserViewer({required this.request, required this.id, required this.api, super.key});
  final BrowserHelpRequest request;
  final String id;
  final CoreApi api;
  @override
  State<BrowserViewer> createState() => _BrowserViewerState();
}

class _BrowserViewerState extends State<BrowserViewer> {
  final _key = nacl.PrivateKey.generate();
  late final _box = nacl.Box(
    myPrivateKey: _key,
    theirPublicKey: nacl.PublicKey(Uint8List.fromList(widget.request.publicKey)),
  );
  final _text = TextEditingController();
  final _input = FocusNode();
  Timer? _timer;
  Uint8List? _jpeg;
  double _ratio = 1;
  int _seq = 0;
  bool _returning = false;
  String? _error;
  late String _origin = widget.request.origin;
  Future<void> _queue = Future.value();

  @override
  void initState() {
    super.initState();
    _send('frame');
  }

  @override
  void dispose() {
    _timer?.cancel();
    _input.dispose();
    _text.dispose();
    super.dispose();
  }

  void _send(String type, [Map<String, Object> fields = const {}]) {
    if (_returning) return;
    _timer?.cancel();
    if (type == 'return') setState(() => _returning = true);
    final origin = _origin;
    _queue = _queue.then((_) async {
      if (!mounted) return;
      _timer?.cancel();
      if (_error != null && type != 'frame') {
        if (_returning) setState(() => _returning = false);
        return;
      }
      try {
        final seq = ++_seq;
        final plain = utf8.encode(jsonEncode({'seq': seq, 'type': type, 'origin': origin, ...fields}));
        final reply = await widget.api.viewer(
          widget.request.conversation,
          widget.id,
          _key.publicKey.toList(),
          base64Encode(_box.encrypt(plain).toList()),
        );
        if (!mounted) return;
        if (reply['returned'] == true && type == 'return') {
          Navigator.of(context).pop();
          return;
        }
        final decoded = _box.decrypt(
          nacl.EncryptedMessage.fromList(base64Decode(reply['ciphertext'] as String)),
        );
        final frame = jsonDecode(utf8.decode(decoded)) as Map<String, dynamic>;
        if (frame['seq'] != seq) throw const FormatException();
        final next = frame['origin'] as String;
        if (next != _origin) _text.clear();
        setState(() {
          _error = null;
          _origin = next;
          _ratio = (frame['width'] as int) / (frame['height'] as int);
          _jpeg = base64Decode(frame['jpeg'] as String);
        });
        if (!_returning && next == origin && frame['focus_input'] == true) {
          _input.requestFocus();
        }
        if (!_returning) _timer = Timer(const Duration(milliseconds: 550), () => _send('frame'));
      } on ApiException catch (e) {
        if (!mounted) return;
        setState(() {
          _error = e.message;
          _returning = false;
          _jpeg = null;
        });
      } catch (_) {
        if (!mounted) return;
        setState(() {
          _error = context.l10n.browserCouldNotReadTheProtectedPage;
          _returning = false;
          _jpeg = null;
        });
      }
    });
  }

  void _insert() {
    if (_text.text.isEmpty || _jpeg == null || _returning) return;
    _send('text', {'text': _text.text});
    _text.clear();
  }

  @override
  Widget build(BuildContext context) {
    final ready = _jpeg != null && !_returning;
    Widget control(String label, IconData icon, VoidCallback action) =>
        TRIconButton(label: label, icon: Icon(icon), onPressed: ready ? action : null);
    return TRSurface.page(
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(TRLayoutGap.group),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: TRLayoutGap.inline,
            children: [
              Row(
                spacing: TRLayoutGap.inline,
                children: [
                  TRIconButton(
                    label: context.l10n.browserCloseViewerAndStayPaused,
                    icon: const Icon(LucideIcons.x),
                    onPressed: _returning ? null : () => Navigator.of(context).pop(),
                  ),
                  Expanded(child: TRText(_origin, maxLines: 1, overflow: TextOverflow.ellipsis)),
                  TRButton(
                    intent: AppAction.commit,
                    loading: _returning,
                    onPressed: ready ? () => _send('return') : null,
                    child: Text(context.l10n.browserReturnControl),
                  ),
                ],
              ),
              AppText.detail(context.l10n.browserYouReInControlFinishPrivateSteps),
              Expanded(
                child: switch ((_error, _jpeg)) {
                  (final String error, _) => Center(
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        spacing: TRLayoutGap.inline,
                        children: [
                          ErrorAlert(error),
                          TRButton(
                            onPressed: () => _send('frame'),
                            child: Text(context.l10n.browserRefreshPage),
                          ),
                        ],
                      ),
                    ),
                  ),
                  (_, final Uint8List jpeg) => InteractiveViewer(
                    maxScale: 5,
                    child: Center(
                      child: AspectRatio(
                        aspectRatio: _ratio,
                        child: LayoutBuilder(
                          builder: (context, c) => GestureDetector(
                            onTapUp: ready
                                ? (tap) => _send('click', {
                                    'x': tap.localPosition.dx / c.maxWidth,
                                    'y': tap.localPosition.dy / c.maxHeight,
                                  })
                                : null,
                            child: Image.memory(
                              jpeg,
                              fit: BoxFit.fill,
                              gaplessPlayback: true,
                              semanticLabel: context.l10n.browserLiveBrowserPage,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  _ => Center(child: TRText(context.l10n.browserConnectingToTheBrowser)),
                },
              ),
              Row(
                spacing: TRLayoutGap.inline,
                children: [
                  Expanded(
                    child: TRTextField(
                      controller: _text,
                      focusNode: _input,
                      obscureText: true,
                      enabled: ready,
                      placeholder: context.l10n.browserSelectAFieldAboveThenTypeHere,
                      onEditingComplete: _text.clearComposing,
                      onSubmitted: (_) => _insert(),
                    ),
                  ),
                  TRButton(onPressed: ready ? _insert : null, child: Text(context.l10n.browserInsert)),
                ],
              ),
              Wrap(
                spacing: TRLayoutGap.toolbar,
                runSpacing: TRLayoutGap.toolbar,
                alignment: WrapAlignment.center,
                children: [
                  control(
                    context.l10n.browserScrollUp,
                    LucideIcons.arrowUp,
                    () => _send('scroll', {'dy': -420}),
                  ),
                  control(
                    context.l10n.browserScrollDown,
                    LucideIcons.arrowDown,
                    () => _send('scroll', {'dy': 420}),
                  ),
                  control(
                    context.l10n.browserNextField,
                    LucideIcons.arrowRightToLine,
                    () => _send('key', {'key': 'Tab'}),
                  ),
                  control(
                    context.l10n.browserBackspace,
                    LucideIcons.delete,
                    () => _send('key', {'key': 'Backspace'}),
                  ),
                  control(
                    context.l10n.browserEnter,
                    LucideIcons.cornerDownLeft,
                    () => _send('key', {'key': 'Enter'}),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
