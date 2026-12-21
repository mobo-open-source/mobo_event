import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobo_event/core/services/connectivity_service.dart';
import 'package:mobo_event/core/services/odoo_session_manager.dart';
import 'package:mobo_event/features/login/providers/login_provider.dart';
import 'package:mobo_event/features/login/services/odoo_server_database.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Always online: these tests are about what the Odoo server answers.
class _Online extends Fake implements ConnectivityService {
  @override
  Future<void> ensureInternetOrThrow() async {}

  @override
  Future<void> ensureServerReachable(String serverUrl) async {}

  @override
  void setCurrentServerUrl(String? serverUrl) {}
}

/// A server with `list_db = False` that picks its own database: its login
/// form signs in, `get_session_info` names the database.
class _FakeOdoo {
  /// Odoo's reason for refusing the form sign-in, or null to accept it.
  String? refusal;

  /// Whether the account asks for a two-factor code after the password.
  bool twoFactor = false;

  final List<String> requests = [];

  /// The session cookie of every request made after the form sign-in.
  final List<String?> signedInCookies = [];

  int count(String request) => requests.where((r) => r == request).length;

  Future<http.Response> handle(http.Request request) async {
    final path = request.url.path;
    requests.add('${request.method} $path');
    final cookie = request.headers['Cookie'] ?? '';
    final sid = RegExp(r'session_id=([^;]+)').firstMatch(cookie)?.group(1);

    if (path == '/web/login' && request.method == 'GET') {
      return http.Response(
        '<form><input type="hidden" name="csrf_token" value="tok"/></form>',
        200,
        headers: {'set-cookie': 'session_id=page-sid; Path=/; HttpOnly'},
      );
    }
    if (path == '/web/login') {
      if (refusal != null) {
        return http.Response(
          '<form><p class="alert alert-danger">$refusal</p></form>',
          200,
        );
      }
      return http.Response(
        '',
        303,
        headers: {
          'location': twoFactor ? '/web/login/totp' : '/odoo',
          'set-cookie': 'session_id=form-sid; Path=/; HttpOnly',
        },
      );
    }

    signedInCookies.add(sid);
    if (path == '/web/session/authenticate' || path == '/web/session/destroy') {
      return _json(null);
    }
    if (path == '/web/session/get_session_info') {
      return _json({
        'uid': 2,
        'partner_id': 3,
        'username': 'admin@test',
        'name': 'Admin',
        'user_context': {'lang': 'en_US', 'tz': 'UTC'},
        'is_system': false,
        'is_internal_user': true,
        'server_version': '18.0',
        'server_version_info': [18, 0, 0, 'final', 0, ''],
        'user_companies': {
          'current_company': 1,
          'allowed_companies': {
            '1': {'id': 1, 'name': 'Company'},
          },
        },
        'db': 'picked_db',
      });
    }
    final params = (jsonDecode(request.body) as Map)['params'] as Map;
    final model = params['model'];
    final method = params['method'];
    if (model == 'ir.module.module' && method == 'search_count') {
      return _json(1);
    }
    if (model == 'res.users' && method == 'read') {
      return _json([
        {
          'id': 2,
          'share': false,
          'company_id': [1, 'Company'],
          'company_ids': [1],
        },
      ]);
    }
    if (method == 'has_group' ||
        method == 'has_access' ||
        method == 'check_access_rights') {
      return _json(true);
    }
    return _json([]);
  }

  static http.Response _json(Object? result) => http.Response(
    jsonEncode({'jsonrpc': '2.0', 'id': 1, 'result': result}),
    200,
    headers: {'content-type': 'application/json'},
  );
}

void main() {
  const secureStorage = MethodChannel(
    'plugins.it_nomads.com/flutter_secure_storage',
  );
  late _FakeOdoo odoo;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, (call) async => null);
    SharedPreferences.setMockInitialValues({});
    ConnectivityService.setInstanceForTesting(_Online());
    await OdooSessionManager.logout();
    odoo = _FakeOdoo();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, null);
  });

  /// Signs in on the login screen of a server that picks its own database.
  Future<(LoginProvider, LoginResult)> signIn(WidgetTester tester) async {
    final provider = LoginProvider();
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Form(key: provider.formKey, child: const SizedBox()),
      ),
    );
    final context = tester.element(find.byType(SizedBox));
    final result = await tester.runAsync(() async {
      // Lets the saved-credentials load finish before the fields are filled.
      await Future<void>.delayed(const Duration(milliseconds: 10));
      provider
        ..urlController.text = 'odoo.test'
        ..emailController.text = 'admin@test'
        ..passwordController.text = 'secret'
        ..serverPicksDatabase = true
        ..databaseSettled = true
        ..urlCheck = true
        ..database = null;
      return http.runWithClient(
        () => provider.login(context),
        () => MockClient(odoo.handle),
      );
    });
    return (provider, result!);
  }

  group('a server that picks its own database', () {
    testWidgets('signs in once, through the login form', (tester) async {
      final (_, result) = await signIn(tester);

      expect(result, LoginResult.success);
      expect(odoo.count('POST /web/login'), 1);
      expect(odoo.count('POST /web/session/authenticate'), 0);
      expect(odoo.count('POST /web/session/destroy'), 0);
    });

    testWidgets('keeps the login form session and the database it reports', (
      tester,
    ) async {
      final (provider, _) = await signIn(tester);

      final session = await tester.runAsync(
        OdooSessionManager.getCurrentSession,
      );
      expect(session?.sessionId, 'form-sid');
      expect(session?.database, 'picked_db');
      final prefs = await tester.runAsync(SharedPreferences.getInstance);
      expect(prefs?.getString('sessionId'), 'form-sid');
      expect(provider.database, 'picked_db');
      expect(
        await tester.runAsync(
          () => OdooServerDatabase.rememberedDatabase('odoo.test'),
        ),
        'picked_db',
      );
      expect(odoo.signedInCookies, everyElement('form-sid'));
    });

    testWidgets("shows Odoo's refusal and signs in no other way", (
      tester,
    ) async {
      odoo.refusal = 'Wrong login/password';

      final (provider, result) = await signIn(tester);

      expect(result, LoginResult.invalidCredentials);
      expect(
        provider.errorMessage,
        'Incorrect email or password. Please check your login credentials.',
      );
      expect(odoo.count('POST /web/session/authenticate'), 0);
    });

    testWidgets('an account with two-factor goes on to the code', (
      tester,
    ) async {
      odoo.twoFactor = true;

      final (_, result) = await signIn(tester);

      expect(result, LoginResult.twoFactorRequired);
      expect(odoo.count('POST /web/session/authenticate'), 0);
    });
  });
}
