import 'invite.dart';
import 'pair_flow_stub.dart' if (dart.library.io) 'pair_flow_io.dart';

/// Pairing requires the native identity and protected credential store.
PairFlow? nativePairFlow(PairFlow? flow) => isMobileNative ? flow : null;

typedef PairOperation = ({Future<void> done, void Function() cancel});

/// cancel must abort pending work (including session activation). onClaimed
/// reports only the local device certificate digest, never a server response.
typedef PairFlow = PairOperation Function(
  ConnectInvite invite,
  Uri endpoint,
  void Function(String deviceFingerprint) onClaimed,
);

/// ConnectInvite validates the raw HTTPS origin before URI normalization.
/// Select exactly one destination. Never retry a relay claim on the direct URL.
Uri pairEndpoint(ConnectInvite invite) {
  if (invite.remote) {
    return invite.relayUrl!.replace(
      scheme: 'wss',
      pathSegments: ['v1', 'pair', invite.serverId, invite.inviteId, 'device'],
    );
  }
  return invite.directUrl!.replace(scheme: 'wss', path: '/connect/v1/pair');
}
