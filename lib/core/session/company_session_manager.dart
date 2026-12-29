import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:odoo_rpc/odoo_rpc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../features/login/data/services/odoo_server_database.dart';
import '../auth/services/auth_service.dart';
import '../network/connectivity_service.dart';
import '../network/odoo_http_client.dart';
import '../storage/password_security.dart';
import '../storage/storage_service.dart';
import 'database_expiry.dart';
import 'models/session_model.dart';
import '../storage/session_token_store.dart';

/// The server no longer accepts the active session: it was logged out in
/// Odoo (Preferences → Security → Devices), the password changed, or
/// `db_name` moved the server to another database. A
/// [OdooSessionExpiredException], so every screen that already handles an
/// expired session handles this one too.
class SessionEndedException extends OdooSessionExpiredException {
  SessionEndedException() : super(userMessage);

  /// What the user is told.
  static const String userMessage =
      'Your session has expired. Please sign in again.';

  @override
  String toString() => userMessage;
}

/// The account in use: the server, database and user a session belongs to.
typedef _Account = ({String url, String database, int? userId});

/// Central manager for handling Odoo sessions and company context across the application.
///
/// This class is responsible for:
/// - Managing the active [OdooClient] instance
/// - Caching and restoring [SessionModel]
/// - Handling company switching and multi-company context
/// - Persisting session data using SharedPreferences
/// - Signing out once the server has ended the session
/// - Providing safe RPC call wrappers (`callKwWithCompany`, `safeCallKw`, etc.)
///
/// It acts as a single source of truth for session state and ensures that all
/// RPC calls include the correct company context (`company_id` and `allowed_company_ids`).
class CompanySessionManager {
  static OdooClient? _client;
  static SessionModel? _cachedSession;

  static Future<bool>? _refreshInFlight;

  static DateTime? _lastAuthTime;

  static const Duration _sessionCacheValidDuration = Duration(minutes: 5);

  static Function(SessionModel)? _onSessionUpdated;

  /// A client for the app's calls to the Odoo at [url], signed in as [session]
  /// if given. The ids Odoo renews that session to are stored as they arrive.
  static OdooClient newClient(String url, {OdooSession? session}) {
    final client = OdooClient(
      url,
      sessionId: session,
      httpClient: OdooHttpClient(JsonCookiesClient()),
    );
    if (session != null && session.id.isNotEmpty) {
      _knownIds[client] = session.id;
      client.sessionStream.listen((_) => _storeRenewedId(client));
    }
    return client;
  }

  static void registerSessionListener(Function(SessionModel) callback) {
    _onSessionUpdated = callback;
  }

  static bool _isAuthError(Object e) {
    final errorStr = e.toString().toLowerCase();
    return errorStr.contains('401') ||
        errorStr.contains('unauthorized') ||
        errorStr.contains('access denied') ||
        errorStr.contains('invalid session') ||
        errorStr.contains('session expired') ||
        errorStr.contains('authentication') ||
        errorStr.contains('forbidden') ||
        errorStr.contains('403');
  }

  static Future<void> forceRefreshFromPrefs() async {
    _cachedSession = null;
    await getCurrentSession();
  }

  /// Returns the current active session, loading it from cache or SharedPreferences if needed.
  static Future<SessionModel?> getCurrentSession() async {
    if (_cachedSession != null) return _cachedSession;

    final prefs = await SharedPreferences.getInstance();
    final isLoggedIn = prefs.getBool('isLoggedIn') ?? false;
    if (!isLoggedIn) return null;

    final String? sessionId = await SessionTokenStore.getActive();
    final int? userId = prefs.getInt('userId');
    final String? url = prefs.getString('url');

    if (sessionId == null ||
        sessionId.isEmpty ||
        userId == null ||
        url == null ||
        url.isEmpty) {
      return null;
    }

    final List<String> allowedRaw =
        prefs.getStringList('allowed_company_ids') ?? [];
    final List<int> allowedCompanyIds = allowedRaw
        .map((e) => int.tryParse(e) ?? 0)
        .where((e) => e > 0)
        .toList();

    final session = SessionModel(
      sessionId: sessionId,
      userName: prefs.getString('userName'),
      userLogin: prefs.getString('userLogin'),
      userId: userId,
      serverVersion: prefs.getString('serverVersion'),
      userLang: prefs.getString('userLang'),
      partnerId: prefs.getInt('partnerId'),
      userTimezone: prefs.getString('userTimezone'),
      companyId: prefs.getInt('companyId'),
      companyName: prefs.getString('company_name'),
      isSystem: prefs.getBool('isSystem') ?? false,
      version: prefs.getInt('version'),
      allowedCompanyIds: allowedCompanyIds,
    );

    _cachedSession = session;

    ConnectivityService.instance.setCurrentServerUrl(url);
    return session;
  }

  static Future<bool> isSessionValid() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool('isLoggedIn') ?? false;
  }

  static Future<void> notifySessionCreated() async {
    await forceRefreshFromPrefs();
    final session = await getCurrentSession();
    if (session != null) {
      _onSessionUpdated?.call(session);
    }
  }

  static Future<void> loginFromBrowserSession({
    required String sessionId,
    required String url,
    required String database,
    required Map<String, dynamic> sessionInfo,
  }) async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.setBool('isLoggedIn', true);
    await prefs.setString('url', url);
    await prefs.setString('database', database);
    await SessionTokenStore.setActive(sessionId);

    await prefs.setInt('userId', sessionInfo['uid']);
    await prefs.setString('userName', sessionInfo['name']);
    await prefs.setString('userLogin', sessionInfo['login']);
    await prefs.setString(
      'serverVersion',
      sessionInfo['server_version'].toString(),
    );
    // Odoo sends `false` for a language or timezone the user has not set.
    final userContext = sessionInfo['user_context'];
    final lang = userContext is Map ? userContext['lang'] : null;
    final tz = userContext is Map ? userContext['tz'] : null;
    final userLang = lang is String ? lang : 'en_US';
    final userTz = tz is String ? tz : 'UTC';
    await prefs.setString('userLang', userLang);
    await prefs.setString('userTimezone', userTz);
    await prefs.setInt('partnerId', sessionInfo['partner_id']);
    await prefs.setInt('companyId', sessionInfo['company_id']);
    await prefs.setString('company_name', sessionInfo['company_name']);
    await prefs.setBool('isSystem', sessionInfo['is_system'] ?? false);

    final odooSession = OdooSession(
      id: sessionId,
      dbName: database,
      userId: sessionInfo['uid'],
      partnerId: sessionInfo['partner_id'],
      userLogin: sessionInfo['login'],
      userName: sessionInfo['name'],
      userLang: userLang,
      userTz: userTz,
      isSystem: sessionInfo['is_system'] ?? false,
      serverVersion: sessionInfo['server_version'].toString(),
      companyId: sessionInfo['company_id'],
      allowedCompanies: [],
    );

    _client?.close();
    _client = newClient(url, session: odooSession);

    _cachedSession = SessionModel(
      sessionId: sessionId,
      userId: sessionInfo['uid'],
      userName: sessionInfo['name'],
      userLogin: sessionInfo['login'],
      serverVersion: odooSession.serverVersion,
      userLang: odooSession.userLang,
      partnerId: odooSession.partnerId,
      userTimezone: odooSession.userTz,
      companyId: odooSession.companyId,
      companyName: sessionInfo['company_name'],
      isSystem: odooSession.isSystem,
    );

    _lastAuthTime = DateTime.now();
    _onSessionUpdated?.call(_cachedSession!);
  }

  /// Performs full login with username/password and saves the session.
  ///
  /// Handles connectivity checks, authentication via [AuthService],
  /// and initializes the [OdooClient].
  static Future<bool> loginAndSaveSession({
    required String serverUrl,
    required String database,
    required String userLogin,
    required String password,
    totpSessionId,
    bool autoLoadCompanies = true,
  }) => _loginAndSaveSession(
    serverUrl: serverUrl,
    database: database,
    userLogin: userLogin,
    password: password,
    totpSessionId: totpSessionId,
  );

  /// With [renewing], a sign-in the app makes by itself for that account: it
  /// is dropped if the user signed out or switched accounts meanwhile.
  static Future<bool> _loginAndSaveSession({
    required String serverUrl,
    required String database,
    required String userLogin,
    required String password,
    totpSessionId,
    _Account? renewing,
  }) async {
    String normalizedUrl = serverUrl.trim();
    if (!normalizedUrl.startsWith('http://') &&
        !normalizedUrl.startsWith('https://')) {
      normalizedUrl = 'https://$normalizedUrl';
    }

    try {
      await ConnectivityService.instance.ensureInternetOrThrow();
      await ConnectivityService.instance.ensureServerReachable(normalizedUrl);
    } catch (e) {
      rethrow;
    }

    final authService = AuthService();
    final SessionModel? sessionModel = await authService.authenticateOdoo(
      url: normalizedUrl,
      database: database,
      username: userLogin,
      password: password,
      sessionId: totpSessionId,
    );

    if (sessionModel == null) return false;

    // Checked before anything is saved, so an expired database never leaves a
    // logged-in session behind.
    if (await DatabaseExpiry.isExpired(
      serverUrl: normalizedUrl,
      sessionId: sessionModel.sessionId,
    )) {
      throw const DatabaseExpiredException();
    }

    if (renewing != null && await _currentAccount() != renewing) {
      unawaited(
        endServerSession(
          url: normalizedUrl,
          database: database,
          sessionId: sessionModel.sessionId,
        ),
      );
      return false;
    }

    final storage = StorageService();
    await storage.saveSession(sessionModel);
    await storage.saveLoginState(
      isLoggedIn: true,
      database: database,
      url: normalizedUrl,
    );
    if (renewing != null) {
      // Switching back to this account later needs the new session too.
      await SessionTokenStore.setAccount(
        renewing.url,
        renewing.database,
        userLogin,
        sessionModel.sessionId,
      );
    }

    final prefs = await SharedPreferences.getInstance();
    final db = prefs.getString('database') ?? '';
    final sessionId = await SessionTokenStore.getActive() ?? '';
    final serverVersion = prefs.getString('serverVersion') ?? '';
    final userLang = prefs.getString('userLang') ?? '';
    final allowedCompaniesStringList =
        prefs.getStringList('allowedCompanies') ?? [];

    final allowedCompanies = allowedCompaniesStringList
        .map((jsonString) => Company.fromJson(jsonDecode(jsonString)))
        .toList();
    final session = OdooSession(
      id: sessionId,
      userId: prefs.getInt('userId') ?? 0,
      partnerId: prefs.getInt('partnerId') ?? 0,
      userLogin: prefs.getString('userLogin') ?? '',
      userName: prefs.getString('userName') ?? '',
      userLang: userLang,
      userTz: '',
      isSystem: prefs.getBool('isSystem') ?? false,
      dbName: db,
      serverVersion: serverVersion,
      companyId: prefs.getInt('companyId') ?? 1,
      allowedCompanies: allowedCompanies,
    );
    _client?.close();
    _client = null;

    _client = newClient(normalizedUrl, session: session);
    _cachedSession = sessionModel;
    _lastAuthTime = DateTime.now();

    ConnectivityService.instance.setCurrentServerUrl(normalizedUrl);
    _onSessionUpdated?.call(sessionModel);
    await OdooServerDatabase.rememberDatabase(normalizedUrl, database);

    return true;
  }

  static Future<void> clearSessionCache() async {
    _cachedSession = null;
    _client?.close();
    _client = null;
    _lastAuthTime = null;
    _refreshInFlight = null;
  }

  static Future<bool> restoreSession({required int companyId}) async {
    if (companyId <= 0) return false;

    final session = await getCurrentSession();
    if (session == null) return false;

    final url = (await SharedPreferences.getInstance()).getString('url') ?? '';
    if (url.isEmpty) return false;

    try {
      await ConnectivityService.instance.ensureInternetOrThrow();
      await ConnectivityService.instance.ensureServerReachable(url);

      final updatedSession = SessionModel(
        sessionId: SessionTokenStore.latest(session.sessionId),
        userName: session.userName,
        userLogin: session.userLogin,
        userId: session.userId,
        serverVersion: session.serverVersion,
        userLang: session.userLang,
        partnerId: session.partnerId,
        userTimezone: session.userTimezone,
        companyId: companyId,
        companyName: session.companyName,
        isSystem: session.isSystem,
        version: session.version,
      );

      final prefs = await SharedPreferences.getInstance();
      final db = prefs.getString('database') ?? '';
      final sessionId = await SessionTokenStore.getActive() ?? '';
      final serverVersion = prefs.getString('serverVersion') ?? '';
      final userLang = prefs.getString('userLang') ?? '';
      final allowedCompaniesStringList =
          prefs.getStringList('allowedCompanies') ?? [];

      final allowedCompanies = allowedCompaniesStringList
          .map((jsonString) => Company.fromJson(jsonDecode(jsonString)))
          .toList();
      final odooSession = OdooSession(
        id: sessionId,
        userId: prefs.getInt('userId') ?? 0,
        partnerId: prefs.getInt('partnerId') ?? 0,
        userLogin: prefs.getString('userLogin') ?? '',
        userName: prefs.getString('userName') ?? '',
        userLang: userLang,
        userTz: '',
        isSystem: prefs.getBool('isSystem') ?? false,
        dbName: db,
        serverVersion: serverVersion,
        companyId: prefs.getInt('companyId') ?? 1,
        allowedCompanies: allowedCompanies,
      );

      final OdooClient client = newClient(url, session: odooSession);
      await StorageService().saveSession(updatedSession);

      _client = client;
      _cachedSession = updatedSession;
      _lastAuthTime = DateTime.now();
      ConnectivityService.instance.setCurrentServerUrl(url);
      _onSessionUpdated?.call(updatedSession);

      return true;
    } catch (e) {
      return false;
    }
  }

  static Future<void> updateCompanySelection({
    required int companyId,
    required List<int> allowedCompanyIds,
  }) async {
    final session = await getCurrentSession();
    if (session == null) return;

    final updated = SessionModel(
      sessionId: SessionTokenStore.latest(session.sessionId),
      userName: session.userName,
      userLogin: session.userLogin,
      userId: session.userId,
      serverVersion: session.serverVersion,
      userLang: session.userLang,
      partnerId: session.partnerId,
      userTimezone: session.userTimezone,
      companyId: companyId,
      companyName: session.companyName,
      isSystem: session.isSystem,
      version: session.version,
    );

    await StorageService().saveSession(updated);
    _cachedSession = updated;
    _onSessionUpdated?.call(updated);
  }

  static Future<List<Map<String, dynamic>>> getAllowedCompaniesList() async {
    final client = await getClientEnsured();
    final session = await getCurrentSession();
    if (session == null || session.userId == null) return [];

    try {
      final result = await client.callKw({
        'model': 'res.users',
        'method': 'read',
        'args': [
          [session.userId],
          ['company_ids'],
        ],
        'kwargs': {},
      });

      if (result is List && result.isNotEmpty) {
        final companyIds =
            (result[0]['company_ids'] as List?)?.cast<int>() ?? [];
        if (companyIds.isEmpty) return [];

        final companies = await client.callKw({
          'model': 'res.company',
          'method': 'search_read',
          'args': [
            [
              ['id', 'in', companyIds],
            ],
          ],
          'kwargs': {
            'fields': ['id', 'name'],
          },
        });

        if (companies is List) {
          return companies.cast<Map<String, dynamic>>();
        }
      }
    } catch (_) {}

    return [];
  }

  static Future<int?> getSelectedCompanyId() async {
    final session = await getCurrentSession();
    if (session?.companyId != null) {
      return session!.companyId;
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getInt('selected_company_id');
    } catch (_) {
      return null;
    }
  }

  static Future<List<int>> getSelectedAllowedCompanyIds() async {
    final session = await getCurrentSession();
    if (session != null && session.allowedCompanyIds.isNotEmpty) {
      return session.allowedCompanyIds;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getStringList('selected_allowed_company_ids') ?? [];
      return raw.map((e) => int.tryParse(e) ?? -1).where((e) => e > 0).toList();
    } catch (_) {
      return [];
    }
  }

  /// Makes an RPC call with proper company context (`company_id` and `allowed_company_ids`).
  ///
  /// Automatically injects the current company and allowed companies into the context.
  static Future<dynamic> callKwWithCompany(
    Map<String, dynamic> payload, {
    int? companyId,
    List<int>? allowedCompanyIds,
  }) async {
    final map = Map<String, dynamic>.from(payload);

    Map<String, dynamic> kwargs = {};
    final rawKwargs = map['kwargs'];
    if (rawKwargs is Map) {
      kwargs = rawKwargs.map((key, value) => MapEntry(key.toString(), value));
    }

    Map<String, dynamic> ctx = {};
    final rawCtx = kwargs['context'];
    if (rawCtx is Map) {
      ctx = rawCtx.map((key, value) => MapEntry(key.toString(), value));
    }
    int? selectedCompany = companyId;
    List<int>? allowed = allowedCompanyIds;

    if (selectedCompany == null || allowed == null) {
      final session = await getCurrentSession();
      selectedCompany ??= session?.companyId ?? await getSelectedCompanyId();
      allowed ??= session?.allowedCompanyIds.isNotEmpty == true
          ? session!.allowedCompanyIds
          : await getSelectedAllowedCompanyIds();
    }

    if (selectedCompany != null) {
      ctx['company_id'] = selectedCompany;

      // The selected company goes FIRST, not appended. Odoo derives
      // `env.company` from `allowed_company_ids[0]` and ignores the
      // `company_id` context key entirely for that purpose. Appending meant
      // that for a user allowed [1, 3] who had selected 3, every call still
      // ran with `env.company` = 1 — so anything the server scopes to the
      // active company silently used the wrong one. `hr`'s
      // `res.users.employee_id`, for instance, is computed as the employee
      // whose `company_id == env.company.id`, which is why it read back as
      // `false` for a user who plainly has an employee record.
      final rest = {...allowed}..remove(selectedCompany);
      ctx['allowed_company_ids'] = <int>[selectedCompany, ...rest];
    }

    kwargs['context'] = ctx;
    map['kwargs'] = kwargs;

    return callWithSession((client) => client.callKw(map));
  }

  /// Signs in again with the saved password, so the server hands out a
  /// session for the company `CompanyProvider` just made the user's default.
  ///
  /// Not used to recover a session the server ended: [callWithSession]
  /// signs out instead. Concurrent callers share one refresh.
  static Future<bool> refreshSession() {
    return _refreshInFlight ??= _doRefreshSession().whenComplete(() {
      _refreshInFlight = null;
    });
  }

  static Future<bool> _doRefreshSession() async {
    final current = await getCurrentSession();
    final account = await _currentAccount();
    if (current == null || account == null) return false;

    final prefs = await SharedPreferences.getInstance();
    final database = prefs.getString('database') ?? '';
    final url = prefs.getString('url') ?? '';
    final userLogin = current.userLogin ?? '';

    final password = await PasswordSecurity().getPassword(
      url: url,
      database: database,
      username: userLogin,
    );

    if (password == null || password.isEmpty) return false;

    return await _loginAndSaveSession(
      serverUrl: url,
      database: database,
      userLogin: userLogin,
      password: password,
      renewing: account,
    );
  }

  static Future<void> initializeFromBrowserSession() async {
    final prefs = await SharedPreferences.getInstance();

    final String? rawSessionId = prefs.getString('odoo_session_id_raw');
    final String? url = prefs.getString('url');
    final String? database = prefs.getString('database');

    if (rawSessionId == null || rawSessionId.isEmpty) {
      return;
    }
    if (url == null || url.isEmpty) {
      return;
    }
    if (database == null || database.isEmpty) {
      return;
    }

    String cleanSessionId = rawSessionId.trim();
    if (cleanSessionId.contains(';')) {
      cleanSessionId = cleanSessionId.split(';').first.trim();
    }
    if (cleanSessionId.contains('=')) {
      cleanSessionId = cleanSessionId.split('=').last.trim();
    }

    final odooSession = OdooSession(
      id: cleanSessionId,
      dbName: database,
      userId: prefs.getInt('userId') ?? 0,
      partnerId: prefs.getInt('partnerId') ?? 0,
      userLogin: prefs.getString('userLogin') ?? '',
      userName: prefs.getString('userName') ?? '',
      userLang: prefs.getString('userLang') ?? 'en_US',
      userTz: prefs.getString('userTimezone') ?? 'UTC',
      isSystem: prefs.getBool('isSystem') ?? false,
      serverVersion: prefs.getString('serverVersion') ?? '',
      companyId: prefs.getInt('companyId') ?? 1,
      allowedCompanies: [],
    );

    _client?.close();
    _client = null;

    try {
      _client = newClient(url, session: odooSession);

      _cachedSession = SessionModel(
        sessionId: cleanSessionId,
        userId: odooSession.userId,
        userName: odooSession.userName,
        userLogin: odooSession.userLogin,
        serverVersion: odooSession.serverVersion,
        userLang: odooSession.userLang,
        partnerId: odooSession.partnerId,
        userTimezone: odooSession.userTz,
        companyId: odooSession.companyId,
        companyName: prefs.getString('company_name') ?? 'Company',
        isSystem: odooSession.isSystem,
      );

      _lastAuthTime = DateTime.now();

      ConnectivityService.instance.setCurrentServerUrl(url);
      _onSessionUpdated?.call(_cachedSession!);
    } catch (e) {
      _client = null;
      _cachedSession = null;
    }
  }

  static Future<OdooClient> getClientEnsured() async {
    final session = await getCurrentSession();
    if (session == null) throw StateError('No session. Login required.');

    final prefs = await SharedPreferences.getInstance();
    final url = prefs.getString('url') ?? '';
    if (prefs.containsKey('odoo_session_id_raw')) {
      await initializeFromBrowserSession();
      if (_client != null) return _client!;
    }

    final cachedClient = _client;
    if (cachedClient != null &&
        _belongsToSession(cachedClient) &&
        cachedClient.sessionId?.dbName == (prefs.getString('database') ?? '') &&
        _lastAuthTime != null &&
        DateTime.now().difference(_lastAuthTime!) <
            _sessionCacheValidDuration) {
      return cachedClient;
    }

    try {
      await ConnectivityService.instance.ensureInternetOrThrow();
      await ConnectivityService.instance.ensureServerReachable(url);

      final client = await _clientForStoredSession();
      _client = client;
      _lastAuthTime = DateTime.now();
      return client;
    } on NoInternetException {
      return _clientForStoredSession();
    } on ServerUnreachableException {
      return _clientForStoredSession();
    }
  }

  /// A client for the account in use, built from what is stored now: the user
  /// may have signed out or switched while the server was looked up.
  ///
  /// Also used, but not kept in [_client], when the reachability probes fail:
  /// an on-premise server can be reachable without public internet, and
  /// without the session id Odoo would answer "session expired".
  static Future<OdooClient> _clientForStoredSession() async {
    await _storing;
    final current = await getCurrentSession();
    if (current == null) throw StateError('No session. Login required.');

    final prefs = await SharedPreferences.getInstance();
    final allowedCompaniesStringList =
        prefs.getStringList('allowedCompanies') ?? [];
    final allowedCompanies = allowedCompaniesStringList
        .map((jsonString) => Company.fromJson(jsonDecode(jsonString)))
        .toList();
    final session = OdooSession(
      id: current.sessionId,
      userId: prefs.getInt('userId') ?? 0,
      partnerId: prefs.getInt('partnerId') ?? 0,
      userLogin: prefs.getString('userLogin') ?? '',
      userName: prefs.getString('userName') ?? '',
      userLang: prefs.getString('userLang') ?? '',
      userTz: '',
      isSystem: prefs.getBool('isSystem') ?? false,
      dbName: prefs.getString('database') ?? '',
      serverVersion: prefs.getString('serverVersion') ?? '',
      companyId: prefs.getInt('companyId') ?? 1,
      allowedCompanies: allowedCompanies,
    );
    return newClient(prefs.getString('url') ?? '', session: session);
  }

  /// Whether [client] still carries the session in use. Not so once Odoo has
  /// answered it "session expired" (`odoo_rpc` then clears its id), another
  /// client's session was renewed, or another account was signed in to.
  static bool _belongsToSession(OdooClient client) {
    _storeRenewedId(client);
    final live = client.sessionId;
    final cached = _cachedSession;
    return live != null &&
        cached != null &&
        live.id.isNotEmpty &&
        live.id == cached.sessionId &&
        live.userId == cached.userId;
  }

  /// Runs [action] with the active session.
  ///
  /// A failure that looks like a dead session is settled by asking the server
  /// ([_sessionStillValid]) rather than by signing in again with the saved
  /// password. A session the user or the server ended (Odoo's Preferences →
  /// Devices → Log out, a password change, `db_name` moving to another
  /// database) has to stay ended, as it does in the browser:
  /// - the session is gone: the app signs out and opens the server screen
  ///   ([onSessionEnded]), and the call throws [SessionEndedException];
  /// - the server cannot be reached: the error is thrown as it is, and the
  ///   user stays signed in;
  /// - the session holds: the call is retried once.
  static Future<T> callWithSession<T>(
    Future<T> Function(OdooClient client) action,
  ) async {
    final client = await getClientEnsured();
    final account = await _currentAccount();
    // Read before the call: odoo_rpc clears the client's id itself when Odoo
    // answers that the session expired.
    final sessionId = client.sessionId?.id ?? '';
    try {
      final result = await action(client);
      await _storeRenewedId(client);
      return result;
    } catch (e) {
      if (_isNetworkFailure(e)) rethrow;
      if (!_mayBeEndedSession(e)) {
        // The response that failed may still have carried the renewed id.
        await _storeRenewedId(client);
        rethrow;
      }
      // A client without a session says nothing about the user's.
      if (sessionId.isEmpty) rethrow;

      // Nor does the session of an account the user has left while the call
      // ran, and the call is not one to repeat on the new one.
      if (await _currentAccount() != account) rethrow;

      if (identical(client, _client) && !_belongsToSession(client)) {
        // The client dropped its id. Whatever the check below finds, even
        // nothing, the next call needs one built from the stored id.
        _client = null;
        _lastAuthTime = null;
      }

      // About the id in use now: Odoo may have renewed the one this call
      // started with, or the user has signed in again since.
      if (!await _checkSessionOnce(await liveSessionId())) {
        await _endSession();
        throw SessionEndedException();
      }
      final retry = await getClientEnsured();
      final result = await action(retry);
      await _storeRenewedId(retry);
      return result;
    }
  }

  /// Whether [e] says the server could not be reached, rather than anything
  /// about the request or the session.
  static bool _isNetworkFailure(Object e) =>
      e is NoInternetException ||
      e is ServerUnreachableException ||
      e is SocketException ||
      e is TimeoutException ||
      e is http.ClientException;

  /// Called once the server has ended the active session, to sign the user
  /// out and show the server screen. Registered by the app at start-up.
  static Future<void> Function()? onSessionEnded;

  /// Shared in-flight check of the session [_checkedId], so concurrent
  /// failures ask the server once.
  static Future<bool>? _check;
  static String? _checkedId;

  /// Shared in-flight sign-out, so concurrent failures sign out once.
  static Future<void>? _ending;

  /// Asks the server whether the active session still holds, and signs out
  /// if it does not.
  ///
  /// For moments with no call to fail, such as the app coming back to the
  /// foreground after the user logged the device out in Odoo. An unreachable
  /// server, or no one signed in, changes nothing.
  static Future<void> verifySession() async {
    try {
      if (await getCurrentSession() == null) return;
      final sessionId = await liveSessionId();
      if (sessionId.isEmpty) return;
      if (!await _checkSessionOnce(sessionId)) await _endSession();
    } catch (_) {
      // Unreachable is not ended; the next call will tell.
    }
  }

  /// Whether [e] is what Odoo answers a session it no longer has: its
  /// session-expired fault, or an HTML page where JSON was due (its login
  /// page, or a 404 once `db_name` has moved the server to another database).
  static bool _mayBeEndedSession(Object e) =>
      e is OdooSessionExpiredException ||
      e is FormatException ||
      _isAuthError(e) ||
      _isNotFound(e);

  /// Whether [e] is Odoo's JSON "404 Not Found" (`werkzeug.exceptions.NotFound`).
  /// Once `db_name` moves the server to another database, the old session
  /// names no database, so Odoo finds no route for the call and answers 404
  /// instead of "session expired". A genuine 404 passes the session check
  /// and is thrown as before.
  static bool _isNotFound(Object e) {
    if (e is! OdooException) return false;
    final text = e.toString();
    return text.contains('werkzeug.exceptions.NotFound') ||
        text.contains('404 Not Found');
  }

  static Future<bool> _checkSessionOnce(String sessionId) {
    final running = _check;
    if (running != null && _checkedId == sessionId) return running;
    late final Future<bool> check;
    check = _sessionStillValid(sessionId).whenComplete(() {
      if (identical(_check, check)) _check = null;
    });
    _checkedId = sessionId;
    return _check = check;
  }

  /// Whether [sessionId] is still the signed-in user's session. Throws when
  /// that can't be told (see [sessionInfoOf]).
  static Future<bool> _sessionStillValid(String sessionId) async {
    final account = await _currentAccount();
    if (account == null) return false;
    final info = await sessionInfoOf(
      serverUrl: account.url,
      sessionId: sessionId,
    );
    // The answer is about the account that was in use when it was asked for.
    if (await _currentAccount() != account) throw _serverFailed();
    final uid = info?['uid'];
    if (uid is int && uid > 0 && uid == account.userId) return true;
    // Nor does it say anything about an id that has replaced this one since.
    if (await liveSessionId() != sessionId) throw _serverFailed();
    return false;
  }

  /// The account in use, or null when no one is signed in.
  static Future<_Account?> _currentAccount() async {
    final session = await getCurrentSession();
    if (session == null) return null;
    final prefs = await SharedPreferences.getInstance();
    return (
      url: prefs.getString('url') ?? '',
      database: prefs.getString('database') ?? '',
      userId: session.userId,
    );
  }

  /// What Odoo at [serverUrl] says of [sessionId], or null once it no longer
  /// has that session: its session-expired fault, or a 404 for a database it
  /// no longer serves.
  ///
  /// Throws when that can't be told: the server cannot be reached, a proxy or
  /// Wi-Fi login page answers in its place, or Odoo reports a fault of its
  /// own. None of those ends a session.
  static Future<Map<String, dynamic>?> sessionInfoOf({
    required String serverUrl,
    required String sessionId,
  }) async {
    final server = Uri.parse(Uri.parse(serverUrl).origin);
    final client = OdooHttpClient();
    try {
      var response = await _askForSession(client, server, sessionId);
      if (response.statusCode == 404) {
        // Odoo 16 and later also answer 404 while PostgreSQL is down. Asked
        // again after the health check, in case it came back in between.
        await _checkDatabaseServer(client, server);
        response = await _askForSession(client, server, sessionId);
        if (response.statusCode == 404) return null;
      }
      if (response.statusCode != 200) throw _serverFailed();

      dynamic answer;
      try {
        answer = jsonDecode(response.body);
      } on FormatException {
        throw _serverFailed();
      }
      final error = answer is Map ? answer['error'] : null;
      if (error is Map && (error['code'] == 100 || error['code'] == 404)) {
        return null;
      }
      final result = answer is Map ? answer['result'] : null;
      if (result is! Map) throw _serverFailed();
      return Map<String, dynamic>.from(result);
    } finally {
      client.close();
    }
  }

  static Future<http.Response> _askForSession(
    http.Client client,
    Uri server,
    String sessionId,
  ) => client
      .post(
        server.replace(path: '/web/session/get_session_info'),
        headers: {
          'Content-Type': 'application/json',
          'Cookie': 'session_id=$sessionId',
          'ngrok-skip-browser-warning': 'true',
          ...skipSessionRotationHeader,
        },
        body: jsonEncode({
          'jsonrpc': '2.0',
          'method': 'call',
          'params': const {},
        }),
      )
      .timeout(const Duration(seconds: 20));

  /// Throws while Odoo at [server] reports that it can't reach PostgreSQL, and
  /// while it is not Odoo that answers: a proxy or tunnel can give a 404 for
  /// every page as long as Odoo is stopped.
  ///
  /// Odoo 15 and older have no health page (404), but they end the session
  /// themselves when PostgreSQL is down.
  static Future<void> _checkDatabaseServer(
    http.Client client,
    Uri server,
  ) async {
    final health = await client
        .get(
          server.replace(
            path: '/web/health',
            queryParameters: const {'db_server_status': '1'},
          ),
        )
        .timeout(const Duration(seconds: 20));
    if (health.statusCode == 200 && _isHealthAnswer(health.body)) return;
    if (health.statusCode == 404 && await _odooAnswers(client, server)) return;
    throw _serverFailed();
  }

  /// Whether [body] is Odoo's health answer. A website that answers in Odoo's
  /// place can give a 200 for every address.
  static bool _isHealthAnswer(String body) {
    try {
      final answer = jsonDecode(body);
      return answer is Map && answer['status'] != null;
    } on FormatException {
      return false;
    }
  }

  /// Whether Odoo itself answers at [server]: every version older than the
  /// health page has this one, with or without a database.
  static Future<bool> _odooAnswers(http.Client client, Uri server) async {
    final response = await client
        .post(
          server.replace(path: '/web/webclient/version_info'),
          headers: {
            'Content-Type': 'application/json',
            'ngrok-skip-browser-warning': 'true',
          },
          body: jsonEncode({
            'jsonrpc': '2.0',
            'method': 'call',
            'params': const {},
          }),
        )
        .timeout(const Duration(seconds: 20));
    try {
      final answer = jsonDecode(response.body);
      final result = answer is Map ? answer['result'] : null;
      return result is Map && result['server_version'] != null;
    } on FormatException {
      return false;
    }
  }

  static ServerUnreachableException _serverFailed() =>
      ServerUnreachableException(
        'Unable to connect to the server. It may be offline or restarting.',
      );

  /// An [OdooSession] carrying only what a request needs: its id.
  static OdooSession _bareSession(String sessionId, String database) =>
      OdooSession(
        id: sessionId,
        userId: 0,
        partnerId: 0,
        userLogin: '',
        userName: '',
        userLang: '',
        userTz: '',
        isSystem: false,
        dbName: database,
        serverVersion: '',
        companyId: 0,
        allowedCompanies: const [],
      );

  static Future<void> _endSession() {
    return _ending ??= Future(() async {
      if (await getCurrentSession() == null) return;
      await onSessionEnded?.call();
    }).whenComplete(() => _ending = null);
  }

  /// Ends [sessionId] on the server at [url]. Best effort: the local sign-out
  /// is what signs the user out, so this never throws.
  static Future<void> endServerSession({
    required String url,
    required String database,
    required String sessionId,
  }) async {
    if (url.isEmpty || sessionId.isEmpty) return;
    final client = OdooClient(
      url,
      sessionId: _bareSession(sessionId, database),
      httpClient: OdooHttpClient(),
    );
    try {
      await client.destroySession().timeout(const Duration(seconds: 10));
    } catch (_) {
    } finally {
      client.close();
    }
  }

  /// The id the server accepts for the active session now: the live
  /// client's when it belongs to the stored account, else the stored one.
  static Future<String> liveSessionId() async {
    final client = _client;
    if (client != null && _belongsToSession(client)) {
      return client.sessionId!.id;
    }
    return (await getCurrentSession())?.sessionId ??
        await SessionTokenStore.getActive() ??
        '';
  }

  /// The id each client's session was last stored under.
  static final Expando<String> _knownIds = Expando();

  /// The renewed ids still being stored, one after the other.
  static Future<void>? _storing;

  /// Stores the id Odoo renewed [client]'s session to, if it did, so the next
  /// client built, the next launch, a switch back to this account and logout
  /// use an id the server still accepts: Odoo 19 renews it every three hours
  /// and deletes the old one two minutes later.
  static Future<void> _storeRenewedId(OdooClient client) {
    final id = client.sessionId?.id ?? '';
    final previousId = _knownIds[client];
    // Empty once an answer said the session expired: the cookie that came
    // with it is a new, anonymous one.
    if (previousId != null && id.isNotEmpty && id != previousId) {
      _knownIds[client] = id;
      SessionTokenStore.noteRenewal(previousId, id);
      final cached = _cachedSession;
      if (cached != null && cached.sessionId == previousId) {
        _cachedSession = cached.withSessionId(id);
      }
      final earlier = _storing ?? Future<void>.value();
      late final Future<void> storing;
      storing = earlier
          .then((_) => SessionTokenStore.replace(previousId, id))
          .catchError((_) {})
          .whenComplete(() {
            if (identical(_storing, storing)) _storing = null;
          });
      _storing = storing;
    }
    return _storing ?? Future<void>.value();
  }

  static Future<dynamic> safeCallKw(Map<String, dynamic> payload) {
    return callKwWithCompany(payload);
  }

  static Future<dynamic> safeCallKwWithoutCompany(
    Map<String, dynamic> payload,
  ) {
    return callWithSession((client) => client.callKw(payload));
  }
}
