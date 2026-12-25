// The two text files: a name used twice silently hides one of the texts
// (it happened: "From how many stars?" showed an old, unused text).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final names = <String, Set<String>>{};
  for (final lang in ['he', 'en']) {
    test('$lang: no text name appears twice', () {
      final file = File('lib/l10n/app_$lang.arb').readAsStringSync();
      final keys = [
        for (final m in RegExp(
          r'^  "([^"]+)":',
          multiLine: true,
        ).allMatches(file))
          m.group(1)!,
      ];
      final seen = <String>{};
      expect([
        for (final k in keys)
          if (!seen.add(k)) k,
      ], isEmpty);
      names[lang] = {
        for (final k in (jsonDecode(file) as Map<String, dynamic>).keys)
          if (!k.startsWith('@')) k,
      };
    });
  }

  test('every text exists in Hebrew and in English', () {
    expect(names['he']!.difference(names['en']!), isEmpty);
    expect(names['en']!.difference(names['he']!), isEmpty);
  });
}
