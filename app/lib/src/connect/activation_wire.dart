/// Mirrors unum_proto::connect. Only native code assembles the protected
/// frame: prefix, server/account/session UUID bytes, then the stored bearer.
abstract final class ConnectActivationWire {
  static const path = '/connect/v1/session';
  static const replyBytes = 4;
  static const ok = 'UCO1';
  static const rejected = 'UCR1';
  static const unavailable = 'UCE1';
  static const prefix = 'UCA1';
  static const frameBytes = 4 + 3 * 16 + 64;
}
