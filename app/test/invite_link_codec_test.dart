import 'dart:convert';
import 'dart:io';

import 'package:cache/sharing/link_url.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final vectors = jsonDecode(File('test/fixtures/invite_links_v1.json').readAsStringSync()) as Map;
  for (final vector in vectors['valid'] as List) {
    test('v1 decodes ${vector['label']}', () {
      final url = '$groupInvitePrefix${vector['fragment']}';
      final invite = groupInviteFrom(url)!;
      expect(invite.code, vector['code']);
      expect(invite.anchor, vector['anchor']);
      expect(invite.name ?? '', vector['name']);
      final encoded = buildGroupInviteUrl(invite.code, anchor: invite.anchor, groupName: invite.name);
      expect(groupInviteFrom(encoded!)!.name, invite.name);
      if (vector['label'] != 'injection stays text and controls become spaces') {
        expect(encoded, url);
      }
    });
  }

  for (final vector in vectors['invalid'] as List) {
    test('v1 rejects ${vector['label']}', () {
      final url = vector['url'] ?? '$groupInvitePrefix${vector['suffix']}';
      expect(() => groupInviteFrom(url as String), throwsA(isA<BadLinkCode>()));
    });
  }

  test('v1 accepts surrounding whitespace from paste', () {
    final vector = (vectors['valid'] as List).first;
    final url = '$groupInvitePrefix${vector['fragment']}';
    expect(groupInviteFrom(' \t$url \r\n')!.code, vector['code']);
  });

  test('legacy full and opaque links and typed codes keep their existing meanings', () {
    const old = 'CACHE-AAAA-BBBB-CCCC-DDDD';
    final anchor = '0123456789AbCdEf' * 6;
    expect(groupInviteFrom('  cache aaaa bbbb cccc dddd ')!.code, old);
    expect(groupInviteFrom('cachelink:$old')!.anchor, isNull);
    final legacy = groupInviteFrom('cachelink://link/$old?n=Family+Trip&a=$anchor')!;
    expect(legacy.name, 'Family Trip');
    expect(legacy.anchor, anchor.toLowerCase());
    expect(groupInviteFrom('cachelink://link/CACHE-${'A' * 34}'), isNull);
    expect(groupInviteFrom('cachelink:CACHE1-ABCD'), isNull);
    expect(buildGroupInviteUrl(old, anchor: anchor), isNull);
    expect(buildGroupInviteUrl('$old-AAAA', anchor: null), isNull);
    expect(buildGroupInviteUrl('$old-AAAA', anchor: 'abcd'), isNull);
    for (final query in ['a=', 'a', 'a=1234', '%61=%FF', 'a=$anchor&a=$anchor', 'a=$anchor%20', 'a=$anchor ']) {
      expect(() => groupInviteFrom('cachelink:$old?$query'), throwsA(isA<BadLinkCode>()));
    }
  });
}
