// The quiet ring against a real (local) server — see supabase_live_test.dart
// for how to run. The server's line for rings may open many seconds after
// the app joined (a busy, "cold" server): the app must wait for it instead
// of giving up (owner's test info, 2026-12-21: "no ring within 5 s").
import 'dart:io';

import 'package:drivetalk/domain/models.dart';
import 'package:drivetalk/real/supabase_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

final url = Platform.environment['SUPABASE_LIVE_URL'];
final key = Platform.environment['SUPABASE_LIVE_KEY'];

/// Counts the app's requests, and can cut the network.
class _Counting extends http.BaseClient {
  final _inner = http.Client();
  final asked = <String>[];
  var network = true;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest r) {
    final what = r.url.path.split('/').last;
    // (ring_me: the quiet ring checks itself in the background.)
    if (what != 'ring_me') asked.add(what);
    if (!network) throw const SocketException('no network');
    return _inner.send(r);
  }
}

void main() {
  test(
    'one request per refresh — also while free, and also with no network',
    () async {
      final net = _Counting();
      final b = SupabaseRealBackend(
        client: SupabaseClient(url!, key!, httpClient: net),
      );
      await b.start();
      await b.signIn('בדיקת עומס', Gender.unspecified);
      final first = await b.fetchSnapshot();
      net.asked.clear();
      await b.fetchSnapshot(nudge: true);
      expect(net.asked, ['app_refresh'], reason: 'offers and data together');
      expect(b.unchangedCount, 1, reason: 'and nothing changed');
      net.asked.clear();
      net.network = false;
      await expectLater(b.fetchSnapshot(), throwsA(anything));
      expect(net.asked, hasLength(1), reason: 'never 17 more after a failure');
      net.network = true;
      final again = await b.fetchSnapshot();
      expect(again.me.name, first.me.name);
      await b.deleteAccount();
    },
    skip: url == null || key == null ? 'no SUPABASE_LIVE_URL' : false,
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test(
    'the quiet ring works, also when the server opens its line late',
    () async {
      final b = SupabaseRealBackend(client: SupabaseClient(url!, key!));
      await b.start();
      await b.signIn('בדיקת צלצול', Gender.unspecified);
      final w = Stopwatch()..start();
      while (b.realtimeTables.isEmpty ||
          b.realtimeTables.values.any((v) => !v)) {
        if (w.elapsed > const Duration(seconds: 40)) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      // ignore: avoid_print
      print(
        'live after ${w.elapsedMilliseconds} ms: ${b.realtimeTables} '
        '· ${b.liveNote}',
      );
      expect(b.realtimeTables, {'ring': true});
      await b.deleteAccount();
    },
    skip: url == null || key == null ? 'no SUPABASE_LIVE_URL' : false,
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
