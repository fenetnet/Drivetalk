import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart' show parseHttpDate;

/// How far this phone's clock is from the server's (D-185).
///
/// Questions, calls and "free until" carry the server's time. On a phone
/// whose clock is a few minutes off they looked expired, or not started:
/// the question never showed and the call wasn't dialed. Every answer of
/// the server says what time it is there, so no request is added.
class ServerClock {
  /// Added to the phone's time. Zero for a phone that is (nearly) right:
  /// a slow network must not make its clock jump.
  Duration offset = Duration.zero;

  static const _nearly = Duration(seconds: 5);
  static const _tooSlow = Duration(seconds: 10);

  /// The server's clock said [server] in an answer to a request that went
  /// out at [sent] and came back at [got] (this phone's clock).
  void heard(DateTime server, DateTime sent, DateTime got) {
    final took = got.difference(sent);
    if (took.isNegative || took > _tooSlow) return;
    // The header has whole seconds: half a second in the middle.
    final off = server
        .add(const Duration(milliseconds: 500))
        .difference(sent.add(took ~/ 2));
    offset = off.abs() <= _nearly ? Duration.zero : off;
  }
}

/// The app's usual connection; also listens to the server's clock.
class ServerTimeClient extends http.BaseClient {
  ServerTimeClient(this.clock, {http.Client? inner, DateTime Function()? now})
    : _inner = inner ?? http.Client(),
      _now = now ?? DateTime.now;
  final ServerClock clock;
  final http.Client _inner;
  final DateTime Function() _now;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final sent = _now();
    final response = await _inner.send(request);
    // Only the database's own answers (never a stored copy of a photo).
    final date = response.headers['date'];
    if (date != null && request.url.path.startsWith('/rest/v1/')) {
      try {
        clock.heard(parseHttpDate(date), sent, _now());
      } on FormatException {
        // No use: the phone's own clock, as before.
      }
    }
    return response;
  }

  @override
  void close() => _inner.close();
}
