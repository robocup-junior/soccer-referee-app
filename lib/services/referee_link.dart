/// A parsed referee deep link: the capability token and the API base.
typedef RefereeLink = ({String token, Uri baseUri});

/// Parse an HTTPS referee link (`https://<scoreboard host>/r/<token>`) or the
/// custom `rcjrefmate://r/<token>` link. Returns null for anything else.
///
/// The custom link may name any scoreboard server with
/// `?base_url=<http(s) origin>`; the referee confirms a change of server
/// before the match is loaded. A link with an unusable `base_url` is refused:
/// its token does not belong to [defaultBase].
RefereeLink? parseRefereeLink(Uri uri, {required Uri defaultBase}) {
  if (uri.scheme == 'https') {
    final segments = uri.pathSegments;
    if (segments.length < 2 || segments.first != 'r') return null;
    if (uri.host.toLowerCase() != defaultBase.host.toLowerCase()) return null;
    final token = Uri.decodeComponent(segments[1]).trim();
    if (token.isEmpty) return null;
    return (
      token: token,
      baseUri: Uri(
          scheme: 'https', host: uri.host, port: uri.hasPort ? uri.port : null),
    );
  }
  if (uri.scheme != 'rcjrefmate' ||
      uri.host != 'r' ||
      uri.pathSegments.isEmpty) {
    return null;
  }
  final token = Uri.decodeComponent(uri.pathSegments.first).trim();
  if (token.isEmpty) return null;
  final server = uri.queryParameters['base_url'];
  final baseUri = server == null ? defaultBase : _origin(server.trim());
  return baseUri == null ? null : (token: token, baseUri: baseUri);
}

/// Scheme, host and port of [raw], or null when it is no http(s) address.
Uri? _origin(String raw) {
  final uri = Uri.tryParse(raw);
  if (uri == null || uri.host.isEmpty) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  return Uri(
      scheme: uri.scheme, host: uri.host, port: uri.hasPort ? uri.port : null);
}
