import 'package:web_socket_channel/html.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// The default channel drops the browser's close event after a local close.
/// This one ends its stream only when the socket has really closed.
WebSocketChannel connectClosing(Uri uri) => HtmlWebSocketChannel.connect(uri);
