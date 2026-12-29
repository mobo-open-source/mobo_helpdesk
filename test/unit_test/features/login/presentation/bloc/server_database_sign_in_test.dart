import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobo_helpdesk/core/session/models/session_model.dart';
import 'package:mobo_helpdesk/features/login/data/datasources/login_remote_datasource.dart';
import 'package:mobo_helpdesk/features/login/domain/usecases/complete_totp_login_usecase.dart';
import 'package:mobo_helpdesk/features/login/domain/usecases/fetch_database_usecase.dart';
import 'package:mobo_helpdesk/features/login/domain/usecases/load_url_history_usecase.dart';
import 'package:mobo_helpdesk/features/login/domain/usecases/login_usecase.dart';
import 'package:mobo_helpdesk/features/login/domain/usecases/reset_password_usecase.dart';
import 'package:mobo_helpdesk/features/login/presentation/bloc/login_bloc.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

class MockFetchDatabaseUseCase extends Mock implements FetchDatabaseUseCase {}

class MockLoadUrlHistoryUseCase extends Mock implements LoadUrlHistoryUseCase {}

class MockLoginUseCase extends Mock implements LoginUseCase {}

class MockResetPasswordUseCase extends Mock implements ResetPasswordUseCase {}

class MockCompleteTotpLoginUseCase extends Mock
    implements CompleteTotpLoginUseCase {}

const _url = 'https://erp.example.com';

/// Odoo's sign-in form on a server that picks its own database.
const _loginForm =
    '<form method="post"><input type="hidden" name="csrf_token" '
    'value="token"/></form>';

/// `get_session_info` for the session the login form signed in.
const _sessionInfo = {
  'uid': 2,
  'partner_id': 3,
  'username': 'admin',
  'name': 'Administrator',
  'db': 'main',
  'is_system': true,
  'server_version': '18.0',
  'server_version_info': [18, 0, 0, 'final', 0, ''],
  'user_context': {'lang': 'en_US', 'tz': 'UTC', 'uid': 2},
  'user_companies': {
    'current_company': 1,
    'allowed_companies': {
      '1': {'id': 1, 'name': 'My Company'},
    },
  },
};

/// A request the fake server received.
class _Call {
  _Call(this.method, this.path, this.cookie, this.body);

  final String method;
  final String path;
  final String? cookie;
  final String body;
}

/// One answer of the fake server.
class _Reply {
  const _Reply(this.status, [this.body = '', this.headers = const {}]);

  final int status;
  final String body;
  final Map<String, String> headers;
}

String _json(Object? result) =>
    jsonEncode({'jsonrpc': '2.0', 'id': 1, 'result': result});

/// A fake Odoo server that hides its database list and picks `main`. The
/// login form opens session `page` and signs it in as `signed`.
class _Server {
  _Server({this.twoFactor = false});

  final bool twoFactor;
  final calls = <_Call>[];

  int count(String method, String path) =>
      calls.where((c) => c.method == method && c.path == path).length;

  _Reply answer(_Call call) {
    calls.add(call);
    switch (call.path) {
      case '/web/login':
        if (call.method == 'GET') {
          return const _Reply(200, _loginForm, {
            'set-cookie': 'session_id=page; Path=/; HttpOnly',
          });
        }
        if (!call.body.contains('password=secret')) {
          return const _Reply(
            200,
            '<p class="alert alert-danger">Wrong login/password</p>',
          );
        }
        return _Reply(303, '', {
          'location': twoFactor ? '/web/login/totp' : '/odoo',
          'set-cookie': 'session_id=signed; Path=/; HttpOnly',
        });
      case '/web/session/get_session_info':
        return call.cookie == 'session_id=signed'
            ? _Reply(200, _json(_sessionInfo))
            : _Reply(200, _json(null));
      case '/web/session/authenticate':
      case '/web/session/destroy':
        return _Reply(200, _json(null));
    }
    if (call.path.startsWith('/web/dataset/call_kw')) {
      final params = (jsonDecode(call.body) as Map)['params'] as Map;
      return _Reply(
        200,
        _json(params['method'] == 'search_count' ? 1 : <Object>[]),
      );
    }
    return const _Reply(404);
  }
}

/// The server the current test talks to; clients made in an earlier test
/// reach it too.
late _Server _server;

class _Overrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _Client();
}

class _Client implements HttpClient {
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _Request(method, url);

  @override
  Future<HttpClientRequest> postUrl(Uri url) async => _Request('POST', url);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Request implements HttpClientRequest {
  _Request(this.method, this.url);

  @override
  final String method;
  final Uri url;
  final _body = <int>[];

  @override
  final _RequestHeaders headers = _RequestHeaders();

  @override
  void write(Object? object) => _body.addAll(utf8.encode('$object'));

  @override
  Future<void> addStream(Stream<List<int>> stream) =>
      stream.forEach(_body.addAll);

  @override
  Future<HttpClientResponse> close() async => _Response(
    _server.answer(
      _Call(method, url.path, headers.values['cookie'], utf8.decode(_body)),
    ),
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RequestHeaders implements HttpHeaders {
  final values = <String, String>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) =>
      values[name.toLowerCase()] = value.toString();

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _ResponseHeaders implements HttpHeaders {
  _ResponseHeaders(this.values);

  final Map<String, String> values;

  @override
  void forEach(void Function(String name, List<String> values) action) {
    values.forEach((name, value) => action(name, [value]));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  _Response(this.reply) : headers = _ResponseHeaders(reply.headers);

  final _Reply reply;

  @override
  final HttpHeaders headers;

  @override
  int get statusCode => reply.status;

  @override
  String get reasonPhrase => '';

  @override
  int get contentLength => -1;

  @override
  bool get isRedirect => false;

  @override
  bool get persistentConnection => false;

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream.value(utf8.encode(reply.body)).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  HttpOverrides? previousOverrides;
  late MockFetchDatabaseUseCase fetchDatabases;
  late MockLoginUseCase login;
  late LoginBloc bloc;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = _Overrides();
    _server = _Server();
    fetchDatabases = MockFetchDatabaseUseCase();
    login = MockLoginUseCase();
    bloc = LoginBloc(
      fetchDatabasesUseCase: fetchDatabases,
      loadUrlHistoryUseCase: MockLoadUrlHistoryUseCase(),
      loginUseCase: login,
      resetPasswordUseCase: MockResetPasswordUseCase(),
      completeTotpLoginUseCase: MockCompleteTotpLoginUseCase(),
      serverTrustCheck: (_) async => true,
    );
    when(
      () => fetchDatabases.isEnterpriseDatabase(
        any(),
        any(),
        any(),
        any(),
        sessionId: any(named: 'sessionId'),
      ),
    ).thenAnswer((_) async => true);
    when(
      () => login.login(
        url: any(named: 'url'),
        database: any(named: 'database'),
        username: any(named: 'username'),
        password: any(named: 'password'),
        isAddAccount: any(named: 'isAddAccount'),
        sessionId: any(named: 'sessionId'),
      ),
    ).thenAnswer((_) async => SessionModel(sessionId: 'signed'));
    when(() => login.installCheck(any())).thenAnswer((_) async => true);
  });

  tearDown(() async {
    await bloc.close();
    HttpOverrides.global = previousOverrides;
  });

  /// Submits the credentials and waits for the outcome.
  Future<LoginState> submit({
    String password = 'secret',
    String database = '',
    bool serverPicksDatabase = true,
  }) {
    final outcome = bloc.stream.firstWhere(
      (s) =>
          !s.isLoading &&
          (s.isLoginSuccess || s.requiresTotp || s.credentialError != null),
    );
    bloc.add(
      CredentialSubmit(
        protocol: 'https://',
        url: 'erp.example.com',
        database: database,
        username: 'admin',
        password: password,
        serverPicksDatabase: serverPicksDatabase,
      ),
    );
    return outcome;
  }

  group('Signing in on a server that picks its own database', () {
    test('signs in once, and keeps that session', () async {
      final state = await submit();

      expect(state.isLoginSuccess, isTrue, reason: state.credentialError);
      expect(_server.count('POST', '/web/login'), 1);
      expect(_server.count('POST', '/web/session/authenticate'), 0);
      expect(_server.count('POST', '/web/session/destroy'), 0);
      verify(
        () => fetchDatabases.isEnterpriseDatabase(
          _url,
          'main',
          'admin',
          'secret',
          sessionId: 'signed',
        ),
      ).called(1);
      verify(
        () => login.login(
          url: _url,
          database: 'main',
          username: 'admin',
          password: 'secret',
          isAddAccount: false,
          sessionId: 'signed',
        ),
      ).called(1);
    });

    test("a refused password shows Odoo's reason", () async {
      final state = await submit(password: 'wrong');

      expect(
        state.credentialError,
        'Incorrect email or password. Please check your login credentials.',
      );
      verifyNever(
        () => login.login(
          url: any(named: 'url'),
          database: any(named: 'database'),
          username: any(named: 'username'),
          password: any(named: 'password'),
          isAddAccount: any(named: 'isAddAccount'),
          sessionId: any(named: 'sessionId'),
        ),
      );
    });

    test('two-factor accounts go on to their code', () async {
      _server = _Server(twoFactor: true);

      final state = await submit();

      expect(state.requiresTotp, isTrue);
      expect(_server.count('POST', '/web/session/authenticate'), 0);
      expect(_server.count('POST', '/web/session/destroy'), 0);
    });

    test('a chosen database still signs in by name', () async {
      final state = await submit(database: 'db1', serverPicksDatabase: false);

      expect(state.isLoginSuccess, isTrue);
      expect(_server.count('POST', '/web/login'), 0);
      verify(
        () => login.login(
          url: _url,
          database: 'db1',
          username: 'admin',
          password: 'secret',
          isAddAccount: false,
          sessionId: null,
        ),
      ).called(1);
    });
  });

  test('the Enterprise check runs on the signed-in session', () async {
    final isEnterprise = await LoginRemoteDatasourceImpl().fetchVersionInfo(
      _url,
      'main',
      'admin',
      'secret',
      sessionId: 'signed',
    );

    expect(isEnterprise, isTrue);
    expect(_server.count('POST', '/web/session/authenticate'), 0);
    final calls = _server.calls.where(
      (c) => c.path.startsWith('/web/dataset/call_kw'),
    );
    expect(calls.map((c) => c.cookie).toSet(), {'session_id=signed'});
  });
}
