// The real SupabaseRealBackend against a small pretend server on this
// machine (HTTP + the live line): what a busy server does to it (D-185).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drivetalk/domain/models.dart';
import 'package:drivetalk/real/supabase_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const me = '11111111-1111-4111-8111-111111111111';

typedef Answer = FutureOr<(int, Object?)> Function(Map body);

class PretendServer {
  late HttpServer _http;
  final asked = <String>[];
  final sockets = <WebSocket>[];
  final joined = <String>[];
  final rpc = <String, Answer>{};

  String get url => 'http://127.0.0.1:${_http.port}';

  Future<void> start() async {
    _http = await HttpServer.bind('127.0.0.1', 0);
    _http.listen((r) async {
      if (WebSocketTransformer.isUpgradeRequest(r)) {
        final ws = await WebSocketTransformer.upgrade(r);
        sockets.add(ws);
        ws.listen((raw) {
          final m = jsonDecode(raw as String) as List;
          if (m[3] == 'phx_join') joined.add(m[2] as String);
          if (closed || ws.readyState != WebSocket.open) return;
          ws.add(
            jsonEncode([
              m[0],
              m[1],
              m[2],
              'phx_reply',
              {
                'status': 'ok',
                'response': {
                  'postgres_changes': [
                    if (m[3] == 'phx_join')
                      for (final (i, c)
                          in ((((m[4] as Map)['config']
                                          as Map?)?['postgres_changes']
                                      as List?) ??
                                  const [])
                              .indexed)
                        {...c as Map, 'id': i + 1},
                  ],
                },
              },
            ]),
          );
        });
        return;
      }
      final text = await utf8.decodeStream(r);
      final path = r.uri.path;
      final name = path.split('/').last;
      asked.add(name);
      Object? body;
      try {
        body = jsonDecode(text);
      } catch (_) {}
      var (status, out) = (200, null as Object?);
      if (path.contains('/auth/v1/')) {
        out = session();
      } else if (rpc[name] case final f?) {
        (status, out) = await f(body is Map ? body : {});
      } else if (name == 'ensure_profile') {
        out = {'id': me, 'display_name': 'אני', 'gender': 'other'};
      } else if (path.contains('/functions/')) {
        out = {};
      } else {
        status = 404;
        out = {
          'code': 'PGRST202',
          'message': 'Could not find the function public.$name',
        };
      }
      r.response.statusCode = status;
      r.response.headers.contentType = ContentType.json;
      r.response.write(jsonEncode(out));
      await r.response.close();
    });
  }

  var closed = false;

  void ping(String topic) {
    for (final ws in sockets) {
      if (closed || ws.readyState != WebSocket.open) continue;
      ws.add(
        jsonEncode([
          null,
          null,
          topic,
          'broadcast',
          {'type': 'broadcast', 'event': 'ping', 'payload': {}},
        ]),
      );
    }
  }

  static Map<String, Object?> session() {
    String b64(Object o) =>
        base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
    final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
    return {
      'access_token':
          '${b64({'alg': 'HS256', 'typ': 'JWT'})}.${b64({'sub': me, 'exp': exp})}.c2ln',
      'token_type': 'bearer',
      'expires_in': 3600,
      'expires_at': exp,
      'refresh_token': 'r',
      'user': {
        'id': me,
        'aud': 'authenticated',
        'role': 'authenticated',
        'created_at': '2026-01-01T00:00:00Z',
        'app_metadata': {},
        'user_metadata': {},
        'is_anonymous': true,
      },
    };
  }

  Future<void> close() async {
    closed = true;
    for (final s in sockets) {
      unawaited(s.close());
    }
    await _http.close(force: true);
  }
}

const busy = (
  503,
  {
    'code': 'PGRST003',
    'message': 'Timed out acquiring connection from connection pool.',
  },
);

void main() {
  late PretendServer server;
  late SupabaseRealBackend b;
  setUp(() async {
    HttpOverrides.global = null; // only 127.0.0.1 below
    server = PretendServer();
    await server.start();
    b = SupabaseRealBackend(client: SupabaseClient(server.url, 'anon'));
  });
  tearDown(() async {
    await b.pauseLive();
    await server.close();
  });

  test('the ring works on a healthy server', () async {
    server.rpc['ring_me'] = (_) {
      Timer(
        const Duration(milliseconds: 50),
        () => server.ping('realtime:u:$me'),
      );
      return (200, true);
    };
    await b.signIn('אני', Gender.unspecified);
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(b.realtimeTables, {'ring': true}, reason: b.liveNote);
  });

  test('ring_me answered "busy" once: the app keeps trying (D-181), and does '
      'not put 5 table lines on the struggling server', () async {
    var n = 0;
    server.rpc['ring_me'] = (_) {
      if (n++ == 0) return busy;
      Timer(
        const Duration(milliseconds: 50),
        () => server.ping('realtime:u:$me'),
      );
      return (200, true);
    };
    await b.signIn('אני', Gender.unspecified);
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(b.realtimeTables, {
      'ring': true,
    }, reason: '${b.liveNote}; joined: ${server.joined}');
  });
}
