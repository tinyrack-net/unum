import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  test('localize known rate limits without replacing specific server guidance', () {
    for (final tag in ['en', 'ko', 'ja']) {
      final l = lookupAppLocalizations(Locale(tag));
      expect(l.serverError('HTTP 429'), l.errorTooManyRequests);
      expect(l.serverError('LLM returned 429 Too Many Requests. Try again later.'), l.errorTooManyRequests);
      expect(l.serverError('Too many sign-in attempts'), l.authRateLimit);
      const details = '429 Too Many Requests: quota resets at 15:00 UTC';
      expect(l.serverError(details), details);
    }
  });
}
