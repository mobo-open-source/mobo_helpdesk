import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobo_helpdesk/core/session/company_session_manager.dart';
import 'package:mobo_helpdesk/core/storage/session_token_store.dart';
import 'package:mobo_helpdesk/core/usecases/reset_session_usecase.dart';
import 'package:odoo_rpc/odoo_rpc.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A session Odoo has ended must stay ended in the app.
///
/// Odoo's Preferences → Devices → Log out deletes the device's session, and a
/// new `db_name` makes the server drop sessions of the old database. The app
/// used to answer the resulting failure by signing in again with the saved
/// password, so the browser was logged out and the app carried on.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const url = 'http://odoo.test';
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  late Map<String, String> secure;
  late _Server server;
  late int endedCalls;

  setUp(() async {
    // A password is saved, so a quiet re-login would be possible. It must not
    // happen.
    secure = {
      'odoo_pass_${url}_demo}_desk@example.com': 'secret',
      SessionTokenStore.accountKey(url, 'demo', 'desk@example.com'): 'old-sid',
      SessionTokenStore.accountKey(url, 'other', 'desk@example.com'):
          'other-sid',
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final args = (call.arguments as Map?) ?? const {};
          final key = args['key'] as String?;
          switch (call.method) {
            case 'read':
              return secure[key];
            case 'write':
              secure[key!] = args['value'] as String;
              return null;
            case 'delete':
              secure.remove(key);
              return null;
            case 'deleteAll':
              secure.clear();
              return null;
            case 'readAll':
              return Map<String, String>.of(secure);
            case 'containsKey':
              return secure.containsKey(key);
          }
          return null;
        });
    SharedPreferences.setMockInitialValues({
      'loggedInAccounts': jsonEncode([
        {
          'url': url,
          'database': 'demo',
          'userLogin': 'desk@example.com',
          'userName': 'Desk User',
          'userId': 2,
        },
        {
          'url': url,
          'database': 'other',
          'userLogin': 'desk@example.com',
          'userName': 'Desk User',
          'userId': 2,
        },
      ]),
    });
    await CompanySessionManager.clearSessionCache();
    server = _Server();
    endedCalls = 0;
    CompanySessionManager.onSessionEnded = () async => endedCalls++;
  });

  tearDown(() {
    CompanySessionManager.onSessionEnded = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<T> online<T>(Future<T> Function() body) =>
      http.runWithClient(body, () => MockClient(server.handle));

  Future<void> login() => CompanySessionManager.loginFromBrowserSession(
    sessionId: 'old-sid',
    url: url,
    database: 'demo',
    sessionInfo: _sessionInfo,
  );

  Future<dynamic> readUser() => CompanySessionManager.safeCallKwWithoutCompany({
    'model': 'res.users',
    'method': 'read',
    'args': [
      [2],
      ['id'],
    ],
    'kwargs': {},
  });

  group('a call on a session the server ended', () {
    test('signs out, and never signs in again by password', () {
      return online(() async {
        await login();
        server.callKw = _Answer.sessionExpired;
        server.sessionInfo = _Answer.sessionExpired;

        await expectLater(readUser(), throwsA(isA<SessionEndedException>()));

        expect(endedCalls, 1);
        expect(server.paths, contains('/web/session/get_session_info'));
        expect(server.paths, isNot(contains('/web/session/authenticate')));
        // The dead session's anonymous cookie is not kept as the session id.
        expect(await SessionTokenStore.getActive(), 'old-sid');
      });
    });

    test('a 404 page once db_name moved the server is an ended session', () {
      return online(() async {
        await login();
        server.callKw = _Answer.notFoundPage;
        server.sessionInfo = _Answer.notFoundPage;

        await expectLater(readUser(), throwsA(isA<SessionEndedException>()));
        expect(endedCalls, 1);
        expect(server.paths, isNot(contains('/web/session/authenticate')));
      });
    });

    test('concurrent failures ask the server once and sign out once', () {
      return online(() async {
        await login();
        server.callKw = _Answer.sessionExpired;
        server.sessionInfo = _Answer.sessionExpired;

        final calls = [readUser(), readUser(), readUser()];
        for (final call in calls) {
          await expectLater(call, throwsA(isA<SessionEndedException>()));
        }
        expect(endedCalls, 1);
        expect(
          server.paths.where((p) => p == '/web/session/get_session_info'),
          hasLength(1),
        );
      });
    });
  });

  group('a call that only looked like an ended session', () {
    test('retries once when the session still holds', () {
      return online(() async {
        await login();
        server.callKw = _Answer.htmlOnce;

        expect(await readUser(), [
          {'id': 2},
        ]);
        expect(endedCalls, 0);
        expect(server.paths, isNot(contains('/web/session/authenticate')));
      });
    });

    test('an unreachable server keeps the session', () {
      return online(() async {
        await login();
        server.callKw = _Answer.sessionExpired;
        server.sessionInfo = _Answer.unreachable;

        await expectLater(readUser(), throwsA(isA<SocketException>()));
        expect(endedCalls, 0);
      });
    });

    test('an ordinary server error is not a session problem', () {
      return online(() async {
        await login();
        server.callKw = _Answer.serverError;

        await expectLater(readUser(), throwsA(isA<OdooException>()));
        expect(server.paths, isNot(contains('/web/session/get_session_info')));
        expect(endedCalls, 0);
      });
    });
  });

  group('verifySession, for the app coming back to the foreground', () {
    test('signs out when the session was ended', () {
      return online(() async {
        await login();
        server.sessionInfo = _Answer.sessionExpired;

        await CompanySessionManager.verifySession();
        expect(endedCalls, 1);
      });
    });

    test('does nothing while the session holds', () {
      return online(() async {
        await login();

        await CompanySessionManager.verifySession();
        expect(endedCalls, 0);
      });
    });

    test('does nothing when no one is signed in', () {
      return online(() async {
        await CompanySessionManager.verifySession();
        expect(server.paths, isEmpty);
        expect(endedCalls, 0);
      });
    });
  });

  group('logout ends the sessions in Odoo', () {
    test('the active one under the id Odoo rotated it to', () {
      return online(() async {
        await login();
        server.setCookie = 'session_id=new-sid; HttpOnly; Path=/';
        await readUser();
        server.setCookie = null;

        expect(await SessionTokenStore.getActive(), 'new-sid');
        expect(
          await SessionTokenStore.getAccount(url, 'demo', 'desk@example.com'),
          'new-sid',
        );

        await ResetSessionUseCase().execute(
          keepOtherAccounts: true,
          endServerSessions: true,
        );
        await pumpEventQueue();

        expect(server.destroyed, ['session_id=new-sid']);
      });
    });

    test('and the saved accounts the Logout button forgets', () {
      return online(() async {
        await login();

        await ResetSessionUseCase().execute(endServerSessions: true);
        await pumpEventQueue();

        expect(
          server.destroyed,
          unorderedEquals(['session_id=old-sid', 'session_id=other-sid']),
        );
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('loggedInAccounts'), isNull);
        expect(await SessionTokenStore.getActive(), isNull);
      });
    });

    test('not when the server already ended the active one', () {
      return online(() async {
        await login();

        await ResetSessionUseCase().execute(keepOtherAccounts: true);
        await pumpEventQueue();

        expect(server.destroyed, isEmpty);
        // Only the ended account is forgotten; the other keeps its session.
        final prefs = await SharedPreferences.getInstance();
        final kept = jsonDecode(prefs.getString('loggedInAccounts')!) as List;
        expect(kept.map((a) => a['database']), ['other']);
        expect(await SessionTokenStore.getActive(), isNull);
        expect(
          await SessionTokenStore.getAccount(url, 'demo', 'desk@example.com'),
          isNull,
        );
        expect(
          await SessionTokenStore.getAccount(url, 'other', 'desk@example.com'),
          'other-sid',
        );
      });
    });
  });
}

enum _Answer {
  ok,
  sessionExpired,
  notFoundPage,
  htmlOnce,
  serverError,
  unreachable,
}

class _Server {
  _Answer callKw = _Answer.ok;
  _Answer sessionInfo = _Answer.ok;

  /// `Set-Cookie` header to attach to `call_kw` answers.
  String? setCookie;

  final paths = <String>[];

  /// `Cookie` header of every `/web/session/destroy` request.
  final destroyed = <String?>[];

  Future<http.Response> handle(http.Request request) async {
    final path = request.url.path;
    paths.add(path);
    if (path == '/web/session/destroy') {
      destroyed.add(request.headers['Cookie']);
      return _json({'result': null});
    }
    if (path == '/web/session/get_session_info') {
      return _answer(sessionInfo, {'uid': 2, 'db': 'demo'});
    }
    if (path.startsWith('/web/dataset/call_kw')) {
      final answer = callKw;
      if (answer == _Answer.htmlOnce) callKw = _Answer.ok;
      return _answer(answer, [
        {'id': 2},
      ], setCookie: setCookie);
    }
    // Odoo without a health page: told apart from a proxy's 404 by this.
    if (path == '/web/webclient/version_info') {
      return _json({
        'result': {'server_version': '15.0'},
      });
    }
    return http.Response('not found', 404);
  }

  Future<http.Response> _answer(
    _Answer answer,
    Object result, {
    String? setCookie,
  }) async {
    switch (answer) {
      case _Answer.ok:
        return _json({'result': result}, setCookie: setCookie);
      case _Answer.sessionExpired:
        return _json({
          'error': {'code': 100, 'message': 'Odoo Session Expired'},
        }, setCookie: 'session_id=anonymous-sid; HttpOnly; Path=/');
      case _Answer.notFoundPage:
        return http.Response(
          '<html><body>404 Not Found</body></html>',
          404,
          headers: {'content-type': 'text/html'},
        );
      case _Answer.htmlOnce:
        return http.Response(
          '<html><body>Login</body></html>',
          200,
          headers: {'content-type': 'text/html'},
        );
      case _Answer.serverError:
        return _json({
          'error': {
            'code': 200,
            'message': 'Odoo Server Error',
            'data': {'message': 'You can only enter positive quantities.'},
          },
        });
      case _Answer.unreachable:
        throw const SocketException('Connection refused');
    }
  }

  http.Response _json(Map<String, dynamic> body, {String? setCookie}) =>
      http.Response(
        jsonEncode({'jsonrpc': '2.0', 'id': 1, ...body}),
        200,
        headers: {
          'content-type': 'application/json',
          if (setCookie != null) 'set-cookie': setCookie,
        },
      );
}

/// `session_info` as Odoo's web client hands it to a browser session.
const Map<String, dynamic> _sessionInfo = {
  'uid': 2,
  'is_system': false,
  'name': 'Desk User',
  'login': 'desk@example.com',
  'partner_id': 3,
  'company_id': 1,
  'company_name': 'Main',
  'server_version': '19.0',
  'user_context': {'lang': 'en_US', 'tz': 'Europe/Brussels'},
};
