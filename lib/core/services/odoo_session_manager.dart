import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:odoo_rpc/odoo_rpc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import '../../features/login/services/odoo_server_database.dart';
import '../exceptions/app_exceptions.dart';
import '../models/appsession.dart';
import '../network/device_user_agent.dart';
import '../network/odoo_http_client.dart';
import '../utils/database_expiry.dart';
import '../utils/odoo_version.dart';
import 'secure_storage_service.dart';
import 'connectivity_service.dart';

/// Outcome of a sign-in attempt.
enum LoginStatus { success, twoFactorEnabled, failed }

/// Whether [error] is Odoo's two-factor (TOTP) challenge rather than a genuine
/// authentication failure.
///
/// `odoo_rpc` cannot deserialise the response Odoo returns for a TOTP-protected
/// account, so the challenge surfaces as a Dart type error mentioning
/// `type 'null'` and `Map<String, ...>`. HTML bodies, 502s and timeouts are
/// excluded so a server fault is never mistaken for a 2FA prompt.
///
/// Every site that routes into `TotpPage` must use this one predicate — the
/// rule is a heuristic over an error string, so duplicated copies drift apart.
bool isTwoFactorChallenge(Object error) {
  final msg = error.toString().toLowerCase();
  return msg.contains("type 'null'") &&
      msg.contains('map<string') &&
      !msg.contains('html') &&
      !msg.contains('502') &&
      !msg.contains('timeout');
}

/// The server no longer accepts the active session: it was logged out in
/// Odoo (Preferences → Devices), the password changed, or `db_name` moved the
/// server to another database. An [OdooSessionExpiredException], so code that
/// already handles an expired session handles this one too.
class SessionEndedException extends OdooSessionExpiredException {
  SessionEndedException() : super(userMessage);

  /// What the user is told.
  static const String userMessage =
      'Your session has expired. Please sign in again.';

  @override
  String toString() => userMessage;
}

/// Signs in to Odoo, keeps the session alive and runs the RPC calls.
class OdooSessionManager {
  static OdooClient? _client;
  static AppSessionData? _cachedSession;
  static bool _isRefreshing = false;
  static DateTime? _lastAuthTime;

  static const int _maxRetries = 3;
  static const Duration _baseDelay = Duration(milliseconds: 500);
  static const Duration _sessionCacheValidDuration = Duration(minutes: 5);

  static OdooClient _newClient(String serverUrl, {OdooSession? sessionId}) {
    final client = OdooClient(
      serverUrl,
      sessionId: sessionId,
      httpClient: OdooHttpClient(JsonCookiesClient()),
    );
    if (sessionId != null) _followRotation(client, sessionId.id);
    return client;
  }

  /// Add to every request that sends a session cookie outside the RPC client
  /// (images, raw HTTP). Those responses are never read for a rotated cookie,
  /// so they must not be the request that triggers Odoo 19's periodic
  /// rotation: the new id would be lost, and the old one dies two minutes
  /// later.
  static const Map<String, String> skipSessionRotationHeader = {
    'X-Odoo-Skip-Session-Rotation-Interval': '1',
  };

  static Function(AppSessionData)? _onSessionUpdated;
  static Function()? _onSessionCleared;
  static Future<void> Function(String previousId, String sessionId)?
  _onSessionIdRotated;

  /// Set callbacks for session lifecycle events
  ///
  /// [onSessionIdRotated] hears of the id Odoo rotated the active session to,
  /// without the session counting as a new one.
  static void setSessionCallbacks({
    Function(AppSessionData)? onSessionUpdated,
    Function()? onSessionCleared,
    Future<void> Function(String previousId, String sessionId)?
    onSessionIdRotated,
  }) {
    _onSessionUpdated = onSessionUpdated;
    _onSessionCleared = onSessionCleared;
    _onSessionIdRotated = onSessionIdRotated;
  }

  /// Check if an error is retryable
  static bool _isRetryableError(Object e) {
    if (e is SocketException) return true;
    if (e is TimeoutException) return true;
    if (e is http.ClientException) return true;

    final errorStr = e.toString().toLowerCase();
    return errorStr.contains('connection reset') ||
        errorStr.contains('timed out') ||
        errorStr.contains('connection refused');
  }

  /// Restore a previously saved session and force a company context
  static Future<bool> restoreSession({required int companyId}) async {
    if (companyId <= 0) return false;

    final saved = await getCurrentSession();
    if (saved == null) return false;

    try {
      await ConnectivityService.instance.ensureInternetOrThrow();
      await ConnectivityService.instance.ensureServerReachable(saved.serverUrl);

      // Create client using stored session ID (no invalid casts)
      final OdooClient client = _newClient(
        saved.serverUrl,
        sessionId: saved.odooSession,
      );

      List<int> allowed = [...saved.allowedCompanyIds];

      // If the allowed list is empty, we might need to fetch defaults.
      // But if it's populated, we trust the user's selection and just ensure the active company is added.
      if (allowed.isEmpty && saved.userId != 0) {
        try {
          final userCompanies = await _fetchUserCompanies(client, saved.userId);
          final loadedAllowed =
              (userCompanies['company_ids'] as List<int>? ?? []);
          if (loadedAllowed.isNotEmpty) allowed = loadedAllowed;
        } catch (_) {}
      }

      if (!allowed.contains(companyId)) {
        allowed.add(companyId);
      }

      final refreshed = saved.copyWith(
        expiresAt: DateTime.now().add(const Duration(hours: 24)),
        selectedCompanyId: companyId,
        allowedCompanyIds: <int>{...allowed}.toList(),
        isStockUser: saved.isStockUser,
      );

      _client = client;
      _cachedSession = refreshed;
      _lastAuthTime = DateTime.now();
      await refreshed.saveToPrefs();
      ConnectivityService.instance.setCurrentServerUrl(refreshed.serverUrl);
      _onSessionUpdated?.call(refreshed);
      return true;
    } on NoInternetException catch (_) {
      return false;
    } on ServerUnreachableException catch (_) {
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Check if an error is authentication-related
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

  /// Get current session from cache or storage
  static Future<AppSessionData?> getCurrentSession() async {
    if (_cachedSession != null) return _cachedSession;

    try {
      final saved = await AppSessionData.fromPrefs();
      if (saved == null) return null;

      if (saved.odooSession.id.isNotEmpty) {
        // `saved` already carries every field `fromPrefs()` read (company
        // selection, expiry, usesTwoFactor, ...) — handing it back directly
        // instead of rebuilding a partial copy is what keeps those from
        // being silently dropped on the first call after a cold start.
        return saved;
      }

      final client = _newClient(saved.serverUrl);
      final odooSession = await client.authenticate(
        saved.database,
        saved.userLogin,
        saved.password,
      );

      final sessionData = AppSessionData(
        odooSession: odooSession,
        password: saved.password,
        serverUrl: saved.serverUrl,
        database: saved.database,
        expiresAt: DateTime.now().add(const Duration(hours: 24)),
        selectedCompanyId: saved.selectedCompanyId,
        allowedCompanyIds: saved.allowedCompanyIds,
        isStockUser: saved.isStockUser,
      );

      _client = client;
      _cachedSession = sessionData;
      _lastAuthTime = DateTime.now();
      ConnectivityService.instance.setCurrentServerUrl(saved.serverUrl);

      return sessionData;
    } catch (_) {
      return null;
    }
  }

  /// Check if current session is valid (not expired)
  static Future<bool> isSessionValid() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool('isLoggedIn') ?? false;
  }

  /// Whether a `res.users.read(['share'])` response describes a portal user.
  ///
  /// Only an explicit `share == true` counts. Anything else — an empty list,
  /// a record without the key, a `null`, a shape that isn't what was asked
  /// for — reads as internal, matching the fail-open stance in
  /// [_assertInternalUser]: a malformed metadata response must never be what
  /// locks a legitimate user out of the app.
  @visibleForTesting
  static bool isPortalUserRead(dynamic readResult) {
    if (readResult is! List || readResult.isEmpty) return false;
    final record = readResult.first;
    if (record is! Map) return false;
    return record['share'] == true;
  }

  /// Whether a raw `session_info` payload describes a portal user.
  ///
  /// Odoo has reported `is_internal_user` in `session_info` since v16, so the
  /// 2FA path can decide without a further request. Only an explicit `false`
  /// rejects: a server that omits the key is read as internal, for the same
  /// reason [isPortalUserRead] is lenient.
  @visibleForTesting
  static bool isPortalSessionInfo(Map<String, dynamic> sessionInfo) =>
      sessionInfo['is_internal_user'] == false;

  /// Rejects a session that belongs to a portal (share) user.
  ///
  /// Called on every path that establishes a session, *before* anything is
  /// persisted, so a rejected login leaves no saved account, no `isLoggedIn`
  /// flag and no cached session behind — the user simply stays on the
  /// credentials screen.
  ///
  /// Detection reads `res.users.share`, which Odoo computes as "not a member
  /// of `base.group_user`" and stores on the user record. It is listed in
  /// `SELF_READABLE_FIELDS` in every supported series, so a portal user is
  /// allowed to read it about themselves — the one field of this check that
  /// had to be confirmed, since the whole point is to run it *as* the user
  /// being rejected.
  ///
  /// A read that fails for any other reason is treated as "internal": locking
  /// a legitimate user out of the app because a metadata call hiccuped is a
  /// far worse failure than letting a portal user reach the access-denied
  /// screens they would have hit before this check existed.
  static Future<void> _assertInternalUser(OdooClient client, int userId) async {
    bool isPortalUser = false;

    try {
      final result = await client.callKw({
        'model': 'res.users',
        'method': 'read',
        'args': [
          [userId],
          ['share'],
        ],
        'kwargs': const {},
      });

      isPortalUser = isPortalUserRead(result);
    } catch (_) {
      return;
    }

    if (!isPortalUser) return;

    // Hand the session back to the server rather than abandoning the cookie,
    // so the rejected login doesn't leave a live session sitting on the
    // Odoo side.
    try {
      await client.destroySession();
    } catch (_) {}

    throw PortalUserException();
  }

  /// Rejects a session whose database has passed its subscription's expiry.
  ///
  /// Called on every path that authenticates with a password, as the very
  /// first thing after the server accepts it — ahead of the portal check and
  /// of anything that is persisted or cached — so an expired database leaves
  /// no saved account, no `isLoggedIn` flag and no cached client behind.
  ///
  /// The server only reveals the expiry to an authenticated user, so this
  /// cannot run any earlier. A probe that can't be read lets the user in; see
  /// [DatabaseExpiry].
  static Future<void> _assertDatabaseNotExpired(OdooClient client) async {
    if (!await DatabaseExpiry.isExpired(client)) return;

    // Hand the session back to the server rather than abandoning the cookie,
    // as for a portal user.
    try {
      await client.destroySession();
    } catch (_) {}

    throw const DatabaseExpiredException();
  }

  /// Login and save session
  static Future<LoginStatus> loginAndSaveSession({
    required String serverUrl,
    required String database,
    required String userLogin,
    required String password,
    bool autoLoadCompanies = true,
    bool otp = false,
    bool usesTwoFactor = false,
    OdooClient? odooClient,

    /// A session Odoo's login form already signed in on [database]: it is
    /// kept as this sign-in instead of signing in again by name.
    String? sessionId,
  }) async {
    if (serverUrl.isEmpty || database.isEmpty || userLogin.isEmpty) {
      throw Exception('Invalid login parameters');
    }

    String normalizedUrl = serverUrl.trim();
    if (!normalizedUrl.startsWith('http://') &&
        !normalizedUrl.startsWith('https://')) {
      normalizedUrl = 'https://$normalizedUrl';
    }

    try {
      await ConnectivityService.instance.ensureInternetOrThrow();
      await ConnectivityService.instance.ensureServerReachable(normalizedUrl);
    } catch (_) {
      rethrow;
    }

    OdooClient client;
    if (!otp) {
      client = _newClient(normalizedUrl);
    } else {
      client = odooClient!;
    }

    // Retry authentication on transient failures
    for (int attempt = 1; attempt <= _maxRetries; attempt++) {
      try {
        OdooSession odooSession;
        if (!otp && sessionId != null) {
          client = await _signedInClient(normalizedUrl, sessionId, database);
          odooSession = client.sessionId!;
        } else if (!otp) {
          odooSession = await client.authenticate(
            database,
            userLogin,
            password,
          );
        } else {
          odooSession = client.sessionId!;
        }

        // Ahead of every other check: an expired database must not leave any
        // trace of a login behind.
        await _assertDatabaseNotExpired(client);

        // Before companies, before prefs, before the cached session: a
        // portal user must not leave any trace of a login behind.
        await _assertInternalUser(client, odooSession.userId);

        int? selectedCompanyId;
        List<int> allowedCompanyIds = [];

        if (autoLoadCompanies) {
          try {
            final userInfo = await _fetchUserCompanies(
              client,
              odooSession.userId,
            );

            // Pick the company from the user's own record instead of a
            // hardcoded id: their default company when it is still allowed,
            // otherwise the first company they do have access to.
            final fetchedAllowed =
                (userInfo['company_ids'] as List?)?.cast<int>() ??
                const <int>[];
            final defaultCompanyId = userInfo['company_id'] as int?;

            if (fetchedAllowed.isNotEmpty) {
              allowedCompanyIds = List<int>.from(fetchedAllowed);
              selectedCompanyId =
                  (defaultCompanyId != null &&
                      fetchedAllowed.contains(defaultCompanyId))
                  ? defaultCompanyId
                  : fetchedAllowed.first;
            } else if (defaultCompanyId != null) {
              // Server only exposed the active company.
              allowedCompanyIds = <int>[defaultCompanyId];
              selectedCompanyId = defaultCompanyId;
            }

            // If neither is known both stay unset and AppSessionData falls
            // back to the company id Odoo returned with the session.
          } catch (_) {}
        }

        bool isStockUser = false;

        final sessionData = AppSessionData(
          odooSession: odooSession,
          password: password,
          serverUrl: normalizedUrl,
          database: database,
          expiresAt: DateTime.now().add(const Duration(hours: 24)),
          selectedCompanyId: selectedCompanyId,
          allowedCompanyIds: allowedCompanyIds,
          isStockUser: isStockUser,
          version: OdooVersion.normalize(odooSession.serverVersion),
          usesTwoFactor: usesTwoFactor,
        );

        await sessionData.saveToPrefs();

        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('lastServerUrl', normalizedUrl);
        await prefs.setString('lastDatabase', database);
        await OdooServerDatabase.rememberDatabase(normalizedUrl, database);

        _client = client;
        _cachedSession = sessionData;
        _lastAuthTime = DateTime.now();

        ConnectivityService.instance.setCurrentServerUrl(normalizedUrl);
        _onSessionUpdated?.call(sessionData);

        return LoginStatus.success;
      } catch (e) {
        // Not a login failure to retry or report as bad credentials — the
        // password was correct, the account is simply the wrong kind. Must
        // be rethrown ahead of every other branch, or the generic handling
        // below would flatten it into `LoginStatus.failed` and the user
        // would be told their credentials were wrong.
        if (e is PortalUserException) rethrow;

        // Same for an expired database — and its wording contains "database",
        // which the string matching below must never get to see. Not
        // retryable either: asking again cannot renew the subscription.
        if (e is DatabaseExpiredException) rethrow;

        if (e is FormatException && e.toString().contains('<html>')) {
          throw Exception(
            'Server returned HTML instead of JSON. Please check server URL and ensure Odoo is running.',
          );
        }

        if (isTwoFactorChallenge(e)) {
          return LoginStatus.twoFactorEnabled;
        }

        // Don't retry credential errors
        if (e.toString().toLowerCase().contains('access denied') ||
            e.toString().toLowerCase().contains('wrong login/password') ||
            e.toString().toLowerCase().contains('invalid database')) {
          return LoginStatus.failed;
        }

        if (attempt < _maxRetries && _isRetryableError(e)) {
          final delay = _baseDelay * attempt;
          await Future.delayed(delay);
          continue;
        }

        // Non-retryable error or exhausted retries
        if (e is NoInternetException || e is ServerUnreachableException) {
          rethrow;
        }
        return LoginStatus.failed;
      }
    }

    return LoginStatus.failed;
  }

  /// Fetch user's company information from Odoo
  static Future<Map<String, dynamic>> _fetchUserCompanies(
    OdooClient client,
    int userId,
  ) async {
    try {
      final result = await client.callKw({
        'model': 'res.users',
        'method': 'read',
        'args': [
          [userId],
          ['company_id', 'company_ids'],
        ],
        'kwargs': {},
      });

      if (result is List && result.isNotEmpty) {
        final userData = result[0];

        // Extract company_id (can be int or [id, name])
        int? companyId;
        if (userData['company_id'] is int) {
          companyId = userData['company_id'];
        } else if (userData['company_id'] is List &&
            userData['company_id'].isNotEmpty) {
          companyId = userData['company_id'][0];
        }

        List<int> companyIds = [];
        if (userData['company_ids'] is List) {
          companyIds = (userData['company_ids'] as List)
              .map((e) => e is int ? e : null)
              .whereType<int>()
              .toList();
        }

        return {'company_id': companyId, 'company_ids': companyIds};
      }

      return {};
    } catch (_) {
      return {};
    }
  }

  /// Authenticate without saving (for account switching)
  static Future<AppSessionData?> authenticate({
    required String serverUrl,
    required String database,
    required String username,
    required String password,

    /// A session Odoo's login form already signed in on [database]: it is
    /// kept as this sign-in instead of signing in again by name.
    String? sessionId,
  }) async {
    if (serverUrl.isEmpty || database.isEmpty || username.isEmpty) {
      throw Exception('Invalid authentication parameters');
    }

    if (password.isEmpty) {
      throw Exception('Empty password - account needs re-authentication');
    }

    String normalizedUrl = serverUrl.trim();
    if (!normalizedUrl.startsWith('http://') &&
        !normalizedUrl.startsWith('https://')) {
      normalizedUrl = 'https://$normalizedUrl';
    }

    await ConnectivityService.instance.ensureInternetOrThrow();
    await ConnectivityService.instance.ensureServerReachable(normalizedUrl);

    var client = _newClient(normalizedUrl);

    for (int attempt = 1; attempt <= _maxRetries; attempt++) {
      try {
        final OdooSession odooSession;
        if (sessionId != null) {
          client = await _signedInClient(normalizedUrl, sessionId, database);
          odooSession = client.sessionId!;
        } else {
          odooSession = await client.authenticate(database, username, password);
        }

        // First, before the cached session or client below is pointed at
        // this account, so a rejection leaves nothing to roll back.
        await _assertDatabaseNotExpired(client);

        // Same rejection as the primary sign-in path — an added account
        // must not slip a portal user past this check just because it's
        // arriving through a different method.
        await _assertInternalUser(client, odooSession.userId);

        // Read before the session is published: on a session with no
        // companies of its own, `callKwWithCompany` falls back to the
        // `selected_allowed_company_ids` preference — which still holds the
        // *previous* account's companies, so the new user's first calls
        // would name companies they have no access to.
        var allowedCompanyIds = <int>[];
        int? selectedCompanyId;
        try {
          final userInfo = await _fetchUserCompanies(
            client,
            odooSession.userId,
          );
          final fetchedAllowed =
              (userInfo['company_ids'] as List?)?.cast<int>() ?? const <int>[];
          if (fetchedAllowed.isNotEmpty) {
            final defaultCompanyId = userInfo['company_id'] as int?;
            allowedCompanyIds = List<int>.from(fetchedAllowed);
            selectedCompanyId =
                (defaultCompanyId != null &&
                    fetchedAllowed.contains(defaultCompanyId))
                ? defaultCompanyId
                : fetchedAllowed.first;
          }
        } catch (_) {
          // Left empty rather than guessed: an empty list sends no
          // allowed_company_ids at all, which is the server's own default,
          // where a wrong guess would deny the user outright.
        }

        final sessionData = AppSessionData(
          odooSession: odooSession,
          password: password,
          serverUrl: normalizedUrl,
          database: database,
          expiresAt: DateTime.now().add(const Duration(hours: 24)),
          selectedCompanyId: selectedCompanyId,
          allowedCompanyIds: allowedCompanyIds,
          version: OdooVersion.normalize(odooSession.serverVersion),
        );

        _cachedSession = sessionData;

        // Without these, `getClientEnsured()` — used by every RPC,
        // including the module check the add-account and switch flows run
        // right after this returns — would keep serving the previous
        // account's still-fresh client, silently checking the wrong server
        // until something else happened to reset it.
        _client = client;
        _lastAuthTime = DateTime.now();
        ConnectivityService.instance.setCurrentServerUrl(normalizedUrl);

        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('lastServerUrl', normalizedUrl);
        await prefs.setString('lastDatabase', database);
        await OdooServerDatabase.rememberDatabase(normalizedUrl, database);
        return sessionData;
      } catch (e) {
        // Must precede every other branch below, or a rejected portal user
        // would be retried or reported as a generic auth failure instead.
        if (e is PortalUserException) rethrow;

        // Likewise an expired database, which must not be retried either.
        if (e is DatabaseExpiredException) rethrow;

        if (e is FormatException && e.toString().contains('<html>')) {
          throw Exception(
            'Server returned HTML instead of JSON. Please check server URL.',
          );
        }

        if (e.toString().toLowerCase().contains('access denied') ||
            e.toString().toLowerCase().contains('wrong login/password')) {
          throw e;
        }

        if (attempt < _maxRetries && _isRetryableError(e)) {
          final delay = _baseDelay * attempt;
          await Future.delayed(delay);
          continue;
        }

        throw e;
      }
    }

    throw Exception('Authentication failed after $_maxRetries attempts');
  }

  /// Update current session (for account switching)
  static Future<void> updateSession(AppSessionData newSession) async {
    _cachedSession = newSession;
    await newSession.saveToPrefs();

    // Clear client to force re-authentication
    _client = null;
    _lastAuthTime = null;

    ConnectivityService.instance.setCurrentServerUrl(newSession.serverUrl);
    _onSessionUpdated?.call(newSession);
  }

  /// Whether [session] can be renewed from the stored password alone.
  ///
  /// False for an account protected by a second factor: Odoo will not return a
  /// usable session for one from the password, so replaying it would burn a
  /// round trip and still leave the user signed out. Such a session has to go
  /// back through the TOTP screen instead.
  static bool canRefreshSilently(AppSessionData session) =>
      !session.usesTwoFactor;

  /// Signs in again with the stored password, for a new session.
  ///
  /// Only for the company switch (`CompanyProvider`), which wants a session
  /// bound to the company just written to the user. Never to recover a
  /// session the server ended: that one has to stay ended (see
  /// [callWithSession]).
  static Future<bool> refreshSession() async {
    // Prevent concurrent refresh attempts
    if (_isRefreshing) {
      await Future.delayed(const Duration(milliseconds: 500));
      return await isSessionValid();
    }

    _isRefreshing = true;
    try {
      final session = await getCurrentSession();

      if (session == null) {
        throw StateError('No Odoo session available. Please login.');
      }

      if (!canRefreshSilently(session)) {
        return false;
      }

      try {
        await ConnectivityService.instance.ensureInternetOrThrow();
        await ConnectivityService.instance.ensureServerReachable(
          session.serverUrl,
        );

        final client = _newClient(session.serverUrl);
        final newOdooSession = await client.authenticate(
          session.database,
          session.userLogin,
          session.password,
        );

        _client = client;

        final refreshedSession = session.copyWith(
          odooSession: newOdooSession,
          expiresAt: DateTime.now().add(const Duration(hours: 24)),
        );

        _cachedSession = refreshedSession;
        _lastAuthTime = DateTime.now();
        await refreshedSession.saveToPrefs();
        _onSessionUpdated?.call(refreshedSession);

        ConnectivityService.instance.setCurrentServerUrl(
          refreshedSession.serverUrl,
        );

        return true;
      } on NoInternetException {
        return false;
      } on ServerUnreachableException {
        return false;
      }
    } finally {
      _isRefreshing = false;
    }
  }

  /// Get authenticated client (nullable version)
  static Future<OdooClient?> getClient() async {
    try {
      return await getClientEnsured();
    } catch (_) {
      return null;
    }
  }

  /// Get authenticated client (throws on error)
  /// Reuses existing client when valid, only re-authenticates when necessary
  static Future<OdooClient> getClientEnsured() async {
    final session = await getCurrentSession();
    if (session == null) {
      throw StateError('No Odoo session available. Please login.');
    }

    // Past the app-side expiry the client is rebuilt from the stored session
    // cookie below, which the server honours for as long as the session
    // lives. It is not renewed with the password: a session the server ended
    // has to stay ended (see [callWithSession]).

    // Reuse existing client if valid — and only if it belongs to the
    // account now active. A client left over from the account just switched
    // away from would otherwise keep answering for the new one.
    if (_client != null &&
        _client!.sessionId?.userId == session.userId &&
        _lastAuthTime != null &&
        DateTime.now().difference(_lastAuthTime!) <
            _sessionCacheValidDuration) {
      return _client!;
    }

    try {
      await ConnectivityService.instance.ensureInternetOrThrow();
      await ConnectivityService.instance.ensureServerReachable(
        session.serverUrl,
      );

      // The client being replaced may have followed a rotation on a call made
      // straight through it; that id is the one the server still knows.
      final previous = _client;
      if (previous != null) await _persistRotatedSessionId(previous);
      // The user may have been signed out while the server was looked up; the
      // old session must not be saved again.
      final current = await getCurrentSession();
      if (current == null) {
        throw StateError('No Odoo session available. Please login.');
      }

      final client = _newClient(
        current.serverUrl,
        sessionId: current.odooSession,
      );

      _client = client;
      _lastAuthTime = DateTime.now();

      final updatedSession = current.copyWith(
        expiresAt: DateTime.now().add(const Duration(hours: 24)),
      );
      _cachedSession = updatedSession;
      await updatedSession.saveToPrefs();

      return client;
    } on NoInternetException {
      return _uncachedClient(session);
    } on ServerUnreachableException {
      return _uncachedClient(session);
    }
  }

  /// Client returned when the reachability probes fail: the request still
  /// gets to try with the saved session, since an on-premise server can be
  /// reachable without public internet. Without the session id, Odoo would
  /// answer it "session expired". Not stored in [_client], so it can't
  /// outlive the outage.
  static OdooClient _uncachedClient(AppSessionData session) =>
      _newClient(session.serverUrl, sessionId: session.odooSession);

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
    final account = await getCurrentSession();
    // Read before the call: `odoo_rpc` clears the client's id itself when
    // Odoo answers that the session expired.
    final sessionId = client.sessionId?.id ?? '';

    try {
      final result = await action(client);
      await _persistRotatedSessionId(client);
      return result;
    } catch (e) {
      // Don't retry on connectivity issues
      if (e is NoInternetException || e is ServerUnreachableException) {
        rethrow;
      }

      if (!_mayBeEndedSession(e)) {
        // The response that failed may still have carried the rotated cookie.
        // Not so for a dead session: its cookie is a new, anonymous one.
        await _persistRotatedSessionId(client);
        rethrow;
      }

      // A client built without a session says nothing about the user's.
      if (sessionId.isEmpty) rethrow;

      // Nor does the session of an account the user has switched away from
      // while the call ran, and the call is not one to repeat on the new one.
      if (await _switchedSince(account)) rethrow;

      if ((client.sessionId?.id ?? '').isEmpty && identical(client, _client)) {
        // The client dropped its id. Whatever the check below finds, even
        // nothing, the next call needs one built from the stored id.
        _client = null;
        _lastAuthTime = null;
      }

      // About the id in use now: Odoo may have replaced the one this call
      // started with, or the user has signed in again since.
      if (!await _checkSessionOnce(await liveSessionId())) {
        await _endSession();
        throw SessionEndedException();
      }
      final retry = await getClientEnsured();
      final result = await action(retry);
      await _persistRotatedSessionId(retry);
      return result;
    }
  }

  /// Called once the server has ended the active session, to sign the user
  /// out and show the server screen. Registered by the app at start-up.
  static Future<void> Function()? onSessionEnded;

  /// Set while [withoutEndingSession] runs.
  static int _quietDepth = 0;

  /// Shared in-flight check, so concurrent failures ask the server once.
  static Future<bool>? _check;

  /// Shared in-flight sign-out, so concurrent failures sign out once.
  static Future<void>? _ending;

  /// Runs [body] without signing out when a session turns out to be ended:
  /// the call still throws [SessionEndedException], and [body] decides.
  static Future<T> withoutEndingSession<T>(Future<T> Function() body) async {
    _quietDepth++;
    try {
      return await body();
    } finally {
      _quietDepth--;
    }
  }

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

  static Future<bool> _checkSessionOnce(String sessionId) => _check ??=
      _sessionStillValid(sessionId).whenComplete(() => _check = null);

  /// Whether [sessionId] is still the signed-in user's session. Throws when
  /// that can't be told (see [sessionInfoOf]).
  static Future<bool> _sessionStillValid(String sessionId) async {
    final session = await getCurrentSession();
    if (session == null) return false;
    final info = await sessionInfoOf(
      serverUrl: session.serverUrl,
      sessionId: sessionId,
    );
    // The answer is about the account that was in use when it was asked for.
    if (await _switchedSince(session)) throw _serverFailed();
    final uid = info?['uid'];
    if (uid is int && uid > 0 && uid == session.userId) return true;
    // Nor does it say anything about an id that has replaced this one since.
    if (await liveSessionId() != sessionId) throw _serverFailed();
    return false;
  }

  /// Whether the user has switched accounts since [before] was the one in use.
  static Future<bool> _switchedSince(AppSessionData? before) async {
    final now = await getCurrentSession();
    return before != null &&
        now != null &&
        (now.userId != before.userId ||
            now.database != before.database ||
            now.serverUrl != before.serverUrl);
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

  /// A client on [sessionId], a session already signed in on [serverUrl]
  /// through Odoo's login form, holding the account as `authenticate` reads
  /// it: from the session's `/web/session/get_session_info`.
  static Future<OdooClient> _signedInClient(
    String serverUrl,
    String sessionId,
    String database,
  ) async {
    final probe = OdooClient(
      serverUrl,
      sessionId: _bareSession(sessionId, database),
      httpClient: OdooHttpClient(JsonCookiesClient()),
    );
    final Object? info;
    try {
      info = await probe.callRPC(
        '/web/session/get_session_info',
        'call',
        <String, dynamic>{},
      );
    } finally {
      probe.close();
    }
    if (info is! Map || info['uid'] is! int) {
      throw OdooException('Authentication failed');
    }
    final session = OdooSession.fromSessionInfo(
      Map<String, dynamic>.from(info),
    ).updateSessionId(probe.sessionId?.id ?? sessionId);
    return _newClient(serverUrl, sessionId: session);
  }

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
    if (_quietDepth > 0) return Future.value();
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

  /// The id the server accepts for the active session now: the live client's
  /// when it belongs to the signed-in user, else the stored one.
  static Future<String> liveSessionId() async {
    final session = await getCurrentSession();
    if (session == null) return '';
    final live = _client?.sessionId;
    if (live != null && live.id.isNotEmpty && live.userId == session.userId) {
      return live.id;
    }
    return session.sessionId;
  }

  /// Stores the id Odoo rotated the session to, so the next client built, the
  /// next launch and the logout use an id the server still knows.
  ///
  /// Odoo 19 and 20 rotate it every three hours and delete the old one two
  /// minutes later. `odoo_rpc` follows the rotation in memory only.
  static Future<void> _persistRotatedSessionId(OdooClient client) async {
    final live = client.sessionId;
    final cached = _cachedSession;
    if (live == null || live.id.isEmpty || cached == null) return;
    // The account may have been switched while the request was in flight;
    // only the one this client was built for may have its id replaced.
    if (!identical(client, _client) || live.userId != cached.userId) return;
    await _replaceSessionId(cached.sessionId, live.id);
  }

  /// Stores the ids Odoo rotates [client]'s session to, starting from [id],
  /// as they arrive: also from calls made straight through the client, and
  /// from clients that are not kept ([_uncachedClient]).
  static void _followRotation(OdooClient client, String id) {
    var stored = id;
    client.sessionStream.listen((_) {
      // Empty by now if that answer said the session expired: the cookie it
      // came with is a new, anonymous one.
      final live = client.sessionId?.id ?? '';
      if (live.isEmpty || live == stored) return;
      final previous = stored;
      stored = live;
      unawaited(_replaceSessionId(previous, live));
    });
  }

  /// Puts [id] wherever [previousId] is stored: the active session, the
  /// preferences and the saved accounts.
  static Future<void> _replaceSessionId(String previousId, String id) async {
    if (previousId.isEmpty || id == previousId) return;
    try {
      final cached = _cachedSession;
      if (cached != null && cached.sessionId == previousId) {
        _cachedSession = cached.copyWith(
          odooSession: cached.odooSession.updateSessionId(id),
        );
      }
      if (_client?.sessionId?.id == previousId) {
        // Another client followed the rotation. The kept one must not put the
        // old id back ([_persistRotatedSessionId]).
        _client = null;
        _lastAuthTime = null;
      }
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString('sessionId') == previousId) {
        await prefs.setString('sessionId', id);
      }
      await _onSessionIdRotated?.call(previousId, id);
    } catch (_) {}
  }

  /// Safe wrapper for callKw with automatic company context injection
  /// This is the recommended method for all RPC calls to ensure proper multi-company support
  static Future<dynamic> safeCallKw(Map<String, dynamic> payload) {
    return callKwWithCompany(payload);
  }

  /// Safe wrapper for callKw WITHOUT company context injection
  /// Use this only for system-level calls that should not be company-filtered
  /// (e.g., fetching company list, user authentication, etc.)
  static Future<dynamic> safeCallKwWithoutCompany(
    Map<String, dynamic> payload,
  ) {
    return callWithSession((client) => client.callKw(payload));
  }

  /// Safe wrapper for callRPC
  static Future<dynamic> safeCallRPC(
    String path,
    String method,
    Map<String, dynamic> args,
  ) {
    return callWithSession((client) => client.callRPC(path, method, args));
  }

  /// Fetch the list of allowed companies (id, name) for the current user.
  /// This performs:
  /// 1) Read user's company_ids
  /// 2) search_read on res.company for id, name
  static Future<List<Map<String, dynamic>>> getAllowedCompaniesList() async {
    try {
      final client = await getClientEnsured();
      final session = await getCurrentSession();
      if (session == null) return [];

      // 1) Get the allowed company IDs from the user record
      final info = await _fetchUserCompanies(client, session.userId);
      final ids = (info['company_ids'] as List?)?.cast<int>() ?? [];

      if (ids.isEmpty) {
        final currentId = info['company_id'] as int?;
        if (currentId != null) {
          ids.add(currentId);
        } else {
          return [];
        }
      }

      // 2) Fetch details for ONLY those specific IDs
      final companiesRes = await safeCallKwWithoutCompany({
        'model': 'res.company',
        'method': 'search_read',
        'args': [
          [
            ['id', 'in', ids],
          ],
        ],
        'kwargs': {
          'fields': ['id', 'name'],
          'order': 'name asc',
        },
      });

      if (companiesRes is List) {
        return companiesRes.cast<Map<String, dynamic>>();
      }
      return [];
    } catch (_) {
      return [];
    }
  }

  /// Convenience helper to retrieve companies and the currently selected company id
  /// for populating dropdowns.
  /// Returns a map: { 'companies': List<Map<String,dynamic>>, 'selectedCompanyId': int? }
  static Future<Map<String, dynamic>> getCompaniesForDropdown() async {
    final companies = await getAllowedCompaniesList();
    final selectedId = await getSelectedCompanyId();
    return {'companies': companies, 'selectedCompanyId': selectedId};
  }

  /// Make authenticated HTTP request with retry logic
  Future<http.Response> makeAuthenticatedRequest(
    String url, {
    Map<String, dynamic>? body,
  }) async {
    final session = await getCurrentSession();
    if (session == null) {
      throw Exception('No active Odoo session');
    }

    final headers = {
      'Cookie': 'session_id=${session.sessionId}',
      ...skipSessionRotationHeader,
      'Content-Type': 'application/json',
      'Accept':
          'application/pdf,application/octet-stream,application/json;q=0.9,*/*;q=0.8',
      'X-Requested-With': 'XMLHttpRequest',
      'Referer': '${session.serverUrl}/web',
      'User-Agent': DeviceUserAgent.value,
    };

    http.Response? lastResponse;
    for (int attempt = 1; attempt <= _maxRetries; attempt++) {
      try {
        final uri = Uri.parse(url);
        final future = body != null
            ? http.post(uri, headers: headers, body: jsonEncode(body))
            : http.get(uri, headers: headers);
        final response = await future.timeout(const Duration(seconds: 20));

        // Check for HTML response (session expired)
        final contentType = response.headers['content-type'] ?? '';
        final isHtml =
            contentType.contains('text/html') ||
            (response.bodyBytes.isNotEmpty &&
                String.fromCharCodes(
                  response.bodyBytes.take(64),
                ).toLowerCase().contains('<!doctype html'));

        // Odoo's login page where a file was due: the session may have been
        // ended, which the server is asked about rather than signed into
        // again with the password.
        if (isHtml) {
          if (!await _checkSessionOnce(session.sessionId)) {
            await _endSession();
            throw SessionEndedException();
          }
          if (attempt < _maxRetries) {
            final delay = _baseDelay * attempt;
            await Future.delayed(delay);
            continue;
          }
        }

        if ([502, 503, 504].contains(response.statusCode) &&
            attempt < _maxRetries) {
          lastResponse = response;
          final delay = _baseDelay * attempt;

          await Future.delayed(delay);
          continue;
        }

        return response;
      } catch (e) {
        if (attempt >= _maxRetries || !_isRetryableError(e)) rethrow;
        final delay = _baseDelay * attempt;

        await Future.delayed(delay);
      }
    }

    if (lastResponse != null) return lastResponse;
    throw Exception('Request to $url failed after $_maxRetries attempts');
  }

  /// Get selected company ID from current session or preferences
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

  /// Get selected allowed company IDs from current session or preferences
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

  /// Update company selection in current session
  static Future<void> updateCompanySelection({
    required int companyId,
    required List<int> allowedCompanyIds,
  }) async {
    final session = await getCurrentSession();
    if (session == null) {
      return;
    }

    List<int> finalAllowedIds = [...allowedCompanyIds];
    if (!finalAllowedIds.contains(companyId)) {
      finalAllowedIds.add(companyId);
    }

    final updatedSession = session.copyWith(
      selectedCompanyId: companyId,
      allowedCompanyIds: finalAllowedIds,
    );

    _cachedSession = updatedSession;
    await updatedSession.saveToPrefs();

    _onSessionUpdated?.call(updatedSession);
  }

  /// Clear company selection from session
  static Future<void> clearCompanySelection() async {
    final session = await getCurrentSession();
    if (session == null) return;

    final updatedSession = session.copyWith(
      selectedCompanyId: null,
      allowedCompanyIds: [],
    );

    _cachedSession = updatedSession;
    await updatedSession.saveToPrefs();

    _onSessionUpdated?.call(updatedSession);
  }

  /// Call Odoo method with company context
  /// Automatically injects company_id and allowed_company_ids into the request context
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

    // Get company info from parameters, session, or preferences (in that order)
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
      // `company_id` key for that purpose, so for a user allowed [1, 3] who
      // had selected 3, every call still ran as company 1 — anything scoped
      // to the active company used the wrong one. `hr`'s
      // `res.users.employee_id`, for instance, is computed per active
      // company, which is why it read back as `false` for a user who plainly
      // has an employee and hid the profile's Work Mobile.
      final rest = {...allowed}..remove(selectedCompany);
      ctx['allowed_company_ids'] = <int>[selectedCompany, ...rest];
    }

    kwargs['context'] = ctx;
    map['kwargs'] = kwargs;

    return callWithSession((client) => client.callKw(map));
  }

  /// Logout and clear session
  static Future<void> logout() async {
    final session = _cachedSession ?? await getCurrentSession();
    if (session?.userId != null) {
      await SecureStorageService.instance.deletePassword(
        'session_password_${session!.userId}',
      );
    }

    _client = null;
    _cachedSession = null;
    _isRefreshing = false;
    _lastAuthTime = null;

    ConnectivityService.instance.setCurrentServerUrl(null);

    final prefs = await SharedPreferences.getInstance();

    // Only remove session-related keys to preserve app settings
    const keysToRemove = [
      'sessionId',
      'userLogin',
      'database',
      'serverUrl',
      'userId',
      'expiresAt',
      'isLoggedIn',
      'selected_company_id',
      'selected_allowed_company_ids',
    ];

    for (final key in keysToRemove) {
      await prefs.remove(key);
    }

    _onSessionCleared?.call();
  }

  /// Clear cached client
  static void clearClientCache() {
    _client = null;
    _lastAuthTime = null;
  }

  /// Get last used server URL
  static Future<String?> getLastServerUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('lastServerUrl');
  }

  /// Get last used database
  static Future<String?> getLastDatabase() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('lastDatabase');
  }

  /// Set last server info
  static Future<void> setLastServerInfo({
    required String serverUrl,
    required String database,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('lastServerUrl', serverUrl);
    await prefs.setString('lastDatabase', database);
  }

  static Future<void> saveSessionFromExistingSession(
    OdooClient client,
    OdooSession session,
    String serverUrl,
    String password, {
    bool usesTwoFactor = false,
    bool persist = true,
  }) async {
    final sessionData = AppSessionData(
      odooSession: session,
      password: password,
      serverUrl: serverUrl,
      database: session.dbName,
      expiresAt: DateTime.now().add(const Duration(hours: 24)),
      selectedCompanyId: session.companyId,
      isStockUser: false,
      allowedCompanyIds: session.allowedCompanies.map((s) => s.id).toList(),
      version: OdooVersion.normalize(session.serverVersion),
      usesTwoFactor: usesTwoFactor,
    );

    if (persist) {
      await sessionData.saveToPrefs();

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('lastServerUrl', serverUrl);
      await prefs.setString('lastDatabase', session.dbName);
    }

    _client = client;
    _cachedSession = sessionData;
    _lastAuthTime = DateTime.now();

    ConnectivityService.instance.setCurrentServerUrl(serverUrl);
    _onSessionUpdated?.call(sessionData);
  }
}
