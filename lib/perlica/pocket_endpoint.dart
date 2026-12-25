/// The exact, local-only request targets for an OpenAI-compatible Pocket API.
class PocketEndpoint {
  const PocketEndpoint._({required this.chat, required this.models});

  final Uri chat;
  final Uri models;

  String get providerFallback => chat.host;
}

final _unsafeText = RegExp(
  r'[\x00-\x1f\x7f-\x9f\u00ad\u061c\u180e\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]',
);
final _httpsAuthority = RegExp(
  r'^https://([^/]+)(?:/|$)',
  caseSensitive: false,
);
final _dnsAuthority = RegExp(r'^[a-zA-Z0-9.-]+(?::\d+)?$');
final _ipv6Authority = RegExp(r'^\[[a-fA-F0-9:.]+\](?::\d+)?$');
final _hostLabel = RegExp(
  r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$',
);

/// Reject control, bidi override and invisible format characters in targets
/// and in provider/model identifiers shown in a confirmation.
bool hasPocketUnsafeCharacters(String value) => _unsafeText.hasMatch(value);

/// A bare HTTPS origin uses `/v1`; a supplied base path is kept as-is.
/// A complete `/chat/completions` path gets no suffix added. The models
/// endpoint is always the sibling `/models` on the very same API base.
PocketEndpoint? normalizePocketEndpoint(String raw) {
  if (raw.length > 4096 || hasPocketUnsafeCharacters(raw)) return null;
  final text = raw.trim();
  if (text.contains(RegExp(r'\s')) || text.contains('\\')) return null;

  // Check the raw authority as well as the parsed fields. In particular,
  // `https://@host/` has an empty userInfo but must not be accepted.
  final authority = _httpsAuthority.firstMatch(text)?.group(1);
  if (authority == null ||
      !(_dnsAuthority.hasMatch(authority) || _ipv6Authority.hasMatch(authority))) {
    return null;
  }
  final uri = Uri.tryParse(text);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.port < 1 ||
      uri.port > 65535) {
    return null;
  }
  if (_dnsAuthority.hasMatch(authority)) {
    final host = uri.host.replaceFirst(RegExp(r'\.$'), '');
    if (host.length > 253 || !host.split('.').every(_hostLabel.hasMatch)) {
      return null;
    }
  }
  try {
    // Inspect the original path, since Uri can canonicalize away `..`
    // segments or repair malformed escapes before exposing its path.
    final rawPath = text.substring('https://'.length + authority.length);
    final decoded = Uri.decodeComponent(rawPath);
    if (hasPocketUnsafeCharacters(decoded) ||
        decoded.contains('\\') ||
        decoded.contains('\uFFFD') ||
        decoded.split('/').any((segment) => segment == '.' || segment == '..') ||
        rawPath.replaceFirst(RegExp(r'/+$'), '').contains('//')) {
      return null;
    }
  } on FormatException {
    return null;
  } on ArgumentError {
    return null;
  }

  const chatSuffix = '/chat/completions';
  final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
  var base = uri.toString().replaceFirst(RegExp(r'/+$'), '');
  if (path.endsWith(chatSuffix)) {
    base = base.substring(0, base.length - chatSuffix.length);
  } else if (path.isEmpty) {
    base += '/v1';
  }
  final chat = '$base$chatSuffix';
  if (chat.length > 4096) return null;
  return PocketEndpoint._(
    chat: Uri.parse(chat),
    models: Uri.parse('$base/models'),
  );
}
