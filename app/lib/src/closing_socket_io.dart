import 'dart:async';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:web_socket/web_socket.dart';
import 'package:web_socket_channel/adapter_web_socket_channel.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// The default adapter stops listening on a local close. This one ends its
/// stream only after the peer's close, or dart:io's own close timeout.
WebSocketChannel connectClosing(Uri uri) =>
    AdapterWebSocketChannel(io.WebSocket.connect('$uri').then<WebSocket>(_ClosingSocket.new));

class _ClosingSocket implements WebSocket {
  _ClosingSocket(this._socket) {
    _socket.listen(
      (data) => _events.add(
        data is String ? TextDataReceived(data) : BinaryDataReceived(Uint8List.fromList(data as List<int>)),
      ),
      onError: _events.addError,
      onDone: () => _events
        ..add(CloseReceived(_socket.closeCode, _socket.closeReason ?? ''))
        ..close(),
    );
  }
  final io.WebSocket _socket;
  final _events = StreamController<WebSocketEvent>();
  @override
  Stream<WebSocketEvent> get events => _events.stream;
  @override
  String get protocol => _socket.protocol ?? '';
  @override
  void sendText(String text) => _socket.add(text);
  @override
  void sendBytes(Uint8List bytes) => _socket.add(bytes);
  @override
  Future<void> close([int? code, String? reason]) => _socket.close(code, reason);
}
