import '../core_client.dart';

/// A socket follows one conversation (or project draft) at a time. An open
/// owns its transcript snapshot even if the model changes before it arrives;
/// only the latest request owns the meter. Revisions belong to one open,
/// not to the lifetime of the page (the server may restart between sockets).
class ChatContextState {
  int _serial = 0;
  int? _opening, _preview, _revision;
  String? _id;
  ContextUsage? _usage;
  ContextUsage? get usage => _usage;

  bool get opening => _opening != null;

  int open(String? id, {bool reconnect = false}) {
    if (!reconnect || id != _id) _usage = null;
    _id = id;
    _revision = null;
    return _opening = _preview = ++_serial;
  }

  void cancelOpen() {
    _opening = null;
    invalidatePreview();
  }

  bool opened(Opened event) {
    if (event.id != _id) return false;
    if (!opening) {
      // In-place regeneration broadcasts a new transcript to all viewers.
      final revision = event.revision;
      if (!event.running || event.requestId != null || revision == null || revision <= (_revision ?? -1)) {
        return false;
      }
      _revision = revision;
      invalidatePreview(clear: true);
      return true;
    }
    final legacy = event.revision == null && event.requestId == null;
    if (!legacy && event.requestId != _opening) return false;
    _revision = event.revision;
    if (_preview == _opening && event.usage != null) _usage = event.usage;
    _opening = null;
    return true;
  }

  int preview() {
    return _preview = ++_serial;
  }

  void invalidatePreview({bool clear = false}) {
    _preview = null;
    if (clear) _usage = null;
  }

  void created(String id) {
    _id = id;
    _revision = _revision == null ? null : 0;
    invalidatePreview();
  }

  bool update(ContextUsage event) {
    if (opening) return false;
    final revision = event.revision;
    if (_revision != null) {
      if (event.id != _id || revision == null || revision < _revision!) return false;
      if (event.requestId == null) {
        // An equal-revision broadcast may already be in the open snapshot.
        if (revision == _revision) return false;
      } else if (event.requestId != _preview) {
        return false;
      }
      _revision = revision;
    } else if (revision != null) {
      return false;
    }
    invalidatePreview();
    _usage = event;
    return true;
  }
}
