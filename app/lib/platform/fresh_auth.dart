import 'dart:convert';

import 'package:http/http.dart' as http;

/// What Cache Server said to a sign-in password typed again (`POST /auth/confirm`).
enum FreshAuthOutcome {
  /// The password is right: [FreshAuthAnswer.token] is good for one change, for a short time.
  ok,

  /// The password is wrong.
  wrong,

  /// Sign-in to this server uses no password, so there is nothing to type again.
  noPassword,

  /// The server could not be asked, or answered something else.
  failed,
}

class FreshAuthAnswer {
  const FreshAuthAnswer(this.outcome, [this.token]);

  final FreshAuthOutcome outcome;
  final String? token;
}

/// Cache on Linux (a browser): proves the person at the screen knows the server's sign-in password before a removal or an unlink. The
/// answer's token goes with that one call (`fresh` of `sharing.call`); it is single-use and short-lived.
Future<FreshAuthAnswer> confirmServerPassword(String password, {http.Client? client, Uri? endpoint}) async {
  final c = client ?? http.Client();
  try {
    final res = await c.post(endpoint ?? Uri.parse('/auth/confirm'), headers: const {'content-type': 'application/json'}, body: jsonEncode({'password': password}));
    if (res.statusCode == 401) return const FreshAuthAnswer(FreshAuthOutcome.wrong);
    Object? body;
    try {
      body = jsonDecode(utf8.decode(res.bodyBytes));
    } catch (_) {}
    if (res.statusCode == 403) {
      final e = body is Map ? body['error'] : null;
      final code = e is Map ? e['code'] : (body is Map ? body['code'] : null);
      return FreshAuthAnswer(code == 'password_not_used' || res.body.contains('password_not_used') ? FreshAuthOutcome.noPassword : FreshAuthOutcome.failed);
    }
    if (res.statusCode == 200 && body is Map && body['ok'] == true) {
      final r = body['result'];
      final t = r is Map ? r['fresh'] : null;
      if (t is String && t.isNotEmpty) return FreshAuthAnswer(FreshAuthOutcome.ok, t);
    }
    return const FreshAuthAnswer(FreshAuthOutcome.failed);
  } catch (_) {
    return const FreshAuthAnswer(FreshAuthOutcome.failed);
  } finally {
    if (client == null) c.close();
  }
}
