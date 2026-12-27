import 'dart:typed_data';

import 'package:cache/nav/voice/prompt_pieces.dart';
import 'package:cache_voice/prepare.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('splitPrompt', () {
    test('a far prompt splits at its comma: the distance, then the instruction', () {
      expect(splitPrompt('In half a mile, turn left onto Main Street.'), ['In half a mile,', 'turn left onto Main Street.']);
    });

    test('the same instruction after different distances gives the same piece, so one build serves them all', () {
      final a = splitPrompt('In 300 meters, turn left onto Main Street.');
      final b = splitPrompt('In 500 meters, turn left onto Main Street.');
      expect(a.last, b.last);
      expect(a.first, isNot(b.first));
    });

    test('sentences first: the opening is one piece per sentence, a short one joined to the next', () {
      expect(splitPrompt('Starting navigation to Home. 21 minutes, 15 miles. Head north on Main Street.'),
          ['Starting navigation to Home.', '21 minutes, 15 miles.', 'Head north on Main Street.']);
    });

    test('a piece of fewer than three words is joined to the next one', () {
      expect(splitPrompt('Turn left. Then keep right at the fork.'), ['Turn left. Then keep right at the fork.']);
      expect(splitPrompt('Keep left, then, in 300 feet, turn right onto Elm Street.'), ['Keep left, then,', 'in 300 feet,', 'turn right onto Elm Street.']);
    });

    test('a short last piece joins the one before it', () {
      expect(splitPrompt('Turn right onto Elm Street, then left.'), ['Turn right onto Elm Street, then left.']);
    });

    test('a prompt with no break, or an empty one, stays whole or gives nothing', () {
      expect(splitPrompt('Turn left onto Main Street'), ['Turn left onto Main Street']);
      expect(splitPrompt('Left.'), ['Left.']);
      expect(splitPrompt('   '), isEmpty);
      expect(splitPrompt(''), isEmpty);
    });

    test('a mark inside a word or number is not a break; only one followed by a space or the end is', () {
      expect(splitPrompt('Continue for 1.5 miles on Highway 20.'), ['Continue for 1.5 miles on Highway 20.']);
    });

    test('the pieces always make the whole prompt again, in order', () {
      for (final t in [
        'In a quarter mile, keep left to stay on Interstate 84 West, then take the exit; keep right.',
        'You have arrived at Cassia Regional Hospital.',
        'Leave the road and head northeast for 300 feet, climbing 120 feet.',
      ]) {
        expect(splitPrompt(t).join(' '), t);
      }
    });
  });

  test('mergeAudio joins pieces end to end at their sample rate', () {
    final a = PcmAudio(Int16List.fromList([1, 2]), 24000);
    final b = PcmAudio(Int16List.fromList([3]), 24000);
    expect(mergeAudio([a]), same(a));
    final m = mergeAudio([a, b]);
    expect(m.samples, [1, 2, 3]);
    expect(m.sampleRate, 24000);
  });
}
