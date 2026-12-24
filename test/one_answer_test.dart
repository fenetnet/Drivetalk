import 'package:drivetalk/real/supabase_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Server 78 (D-173): the one answer is split back into the same parts, in
/// the same order, as the ~20 separate requests gave.
void main() {
  test('the one answer becomes the same parts as the separate requests', () {
    final parts = SupabaseRealBackend.oneAnswerParts({
      'profiles': [
        {'id': 'me', 'display_name': 'אני'},
      ],
      'availability': [
        {'user_id': 'yoni', 'mode': 'free'},
      ],
      'offers': [],
      'talks': [],
      'intents': [],
      'circles': [
        {
          'id': 'c1',
          'name': 'משפחה',
          'circle_members': [
            {'member': 'yoni'},
          ],
        },
      ],
      'ratings': [
        {'friend': 'yoni', 'rating': 3},
      ],
      'activity': [],
      'hide': [
        {'hide_status': false},
      ],
      'others': [],
      'askable': ['yoni'],
      'status': {'asks_today': 1},
      'quick': [],
      'pauses': [],
      'mine': [],
      'auto_yes': {'on': true, 'min': 3},
      'usual': null,
    });
    expect(parts, hasLength(18));
    expect(parts[0].single['id'], 'me');
    expect(parts[1].single['user_id'], 'yoni');
    expect((parts[5].single['circle_members'] as List).single, {
      'member': 'yoni',
    });
    expect(parts[6].single['rating'], 3);
    expect(parts[8].single['hide_status'], false);
    expect(parts[10], [
      {'id': 'yoni'},
    ]);
    expect(parts[11].single['asks_today'], 1);
    expect(parts[15].single['on'], true);
    expect(parts[16], isEmpty, reason: 'a missing part is simply empty');
  });

  test('a struggling server is not asked 17 more questions', () {
    PostgrestException e(String code) =>
        PostgrestException(message: 'x', code: code);
    // No free connection / out of memory / time limit / restarting / 5xx.
    for (final c in ['PGRST003', '53300', '57014', '57P03', '08006', '503']) {
      expect(SupabaseRealBackend.isServerBusy(e(c)), isTrue, reason: c);
    }
    // An older server, or a question it didn't like: the other way is fine.
    for (final c in ['PGRST202', '42883', 'P0001', '42501', '404']) {
      expect(SupabaseRealBackend.isServerBusy(e(c)), isFalse, reason: c);
    }
  });

  test('no status from the server: an empty part, as before', () {
    final parts = SupabaseRealBackend.oneAnswerParts({});
    expect(parts, hasLength(18));
    expect(parts.take(17).every((p) => p.isEmpty), isTrue);
    expect(parts[17].single['n'], 0, reason: 'a server from before 86');
  });
}
