import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobo_event/core/models/appsession.dart';
import 'package:mobo_event/core/services/connectivity_service.dart';
import 'package:mobo_event/core/services/odoo_session_manager.dart';
import 'package:mobo_event/core/services/session_service.dart';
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
  late _Server server;
  late int endedCalls;

  setUp(() async {
    // A password is saved, so a quiet re-login would be possible. It must not
    // happen.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'read' ? 'secret' : null,
        );
    SharedPreferences.setMockInitialValues({});
    await OdooSessionManager.logout();
    server = _Server();
    endedCalls = 0;
    OdooSessionManager.onSessionEnded = () async => endedCalls++;
  });

  tearDown(() {
    OdooSessionManager.onSessionEnded = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<T> online<T>(Future<T> Function() body) =>
      http.runWithClient(body, () => MockClient(server.handle));

  Future<void> login() => OdooSessionManager.saveSessionFromExistingSession(
    OdooClient(url, sessionId: _session('old-sid', 'demo')),
    _session('old-sid', 'demo'),
    url,
    'secret',
  );

  Future<dynamic> readUser() => OdooSessionManager.safeCallKwWithoutCompany({
    'model': 'res.users',
    'method': 'read',
    'args': [
      [2],
      ['id'],
    ],
    'kwargs': {},
  });

  /// Saves a second account in the switcher, signed in to database `other`.
  Future<void> saveOtherAccount() => SessionService.instance.storeAccount(
    AppSessionData(
      odooSession: _session('other-sid', 'other'),
      password: 'secret',
      serverUrl: url,
      database: 'other',
    ),
    'secret',
    markAsCurrent: false,
  );

  group('a call on a session the server ended', () {
    test('signs out, and never signs in again by password', () {
      return online(() async {
        await login();
        server.callKw = _Answer.sessionExpired;
        server.sessionInfo = _Answer.sessionExpired;

        await expectLater(readUser(), throwsA(isA<SessionEndedException>()));

        expect(endedCalls, 1);
        expect(server.paths, isNot(contains('/web/session/authenticate')));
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

    test('a 404 page while Odoo has no database keeps the session', () {
      return online(() async {
        await login();
        server.callKw = _Answer.notFoundPage;
        server.sessionInfo = _Answer.notFoundPage;
        server.healthy = false;

        await expectLater(
          readUser(),
          throwsA(isA<ServerUnreachableException>()),
        );
        expect(endedCalls, 0);
        expect(await OdooSessionManager.getCurrentSession(), isNotNull);
      });
    });

    test(
      "Odoo's JSON 404 once db_name moved the server is an ended session",
      () {
        return online(() async {
          await login();
          server.callKw = _Answer.notFoundJson;
          server.sessionInfo = _Answer.notFoundJson;

          await expectLater(readUser(), throwsA(isA<SessionEndedException>()));
          expect(endedCalls, 1);
          expect(server.paths, isNot(contains('/web/session/authenticate')));
        });
      },
    );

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

    test('signs out of that account only, without ending it in Odoo', () {
      return online(() async {
        await login();
        await saveOtherAccount();
        OdooSessionManager.onSessionEnded = () async {
          endedCalls++;
          await OdooSessionManager.logout();
        };
        server.callKw = _Answer.sessionExpired;
        server.sessionInfo = _Answer.sessionExpired;

        await expectLater(readUser(), throwsA(isA<SessionEndedException>()));
        await pumpEventQueue();

        expect(endedCalls, 1);
        expect(await OdooSessionManager.getCurrentSession(), isNull);
        expect(server.destroyed, isEmpty);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getStringList('stored_accounts'), isNotEmpty);

        // Leaves the switcher as the other tests expect it.
        SessionService.instance.storedAccounts.clear();
      });
    });

    test('a switch to a saved account tries it without signing out', () {
      return online(() async {
        await login();
        server.callKw = _Answer.sessionExpired;
        server.sessionInfo = _Answer.sessionExpired;

        final saved = AppSessionData(
          odooSession: _session('other-sid', 'other'),
          password: 'secret',
          serverUrl: url,
          database: 'other',
        );
        expect(
          await SessionService.instance.isRestoredSessionLive(saved),
          isFalse,
        );
        expect(endedCalls, 0);
        expect(server.paths, isNot(contains('/web/session/authenticate')));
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
      });
    });

    test('a JSON 404 on a session that still holds is thrown as it is', () {
      return online(() async {
        await login();
        server.callKw = _Answer.notFoundJson;

        await expectLater(readUser(), throwsA(isA<OdooException>()));
        expect(server.paths, contains('/web/session/get_session_info'));
        expect(endedCalls, 0);
        expect(await OdooSessionManager.getCurrentSession(), isNotNull);
      });
    });

    test('an unreachable server keeps the session', () {
      return online(() async {
        await login();
        server.callKw = _Answer.sessionExpired;
        server.sessionInfo = _Answer.unreachable;

        await expectLater(readUser(), throwsA(isA<SocketException>()));
        expect(endedCalls, 0);
        expect(await OdooSessionManager.getCurrentSession(), isNotNull);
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

        await OdooSessionManager.verifySession();
        expect(endedCalls, 1);
      });
    });

    test('does nothing while the session holds', () {
      return online(() async {
        await login();

        await OdooSessionManager.verifySession();
        expect(endedCalls, 0);
      });
    });

    test('does nothing when the server cannot be reached', () {
      return online(() async {
        await login();
        server.sessionInfo = _Answer.unreachable;

        await OdooSessionManager.verifySession();
        expect(endedCalls, 0);
      });
    });

    test('does nothing when no one is signed in', () {
      return online(() async {
        await OdooSessionManager.verifySession();
        expect(server.paths, isEmpty);
        expect(endedCalls, 0);
      });
    });
  });

  group('a rotated session id', () {
    test('is stored, so the next launch resumes a live session', () {
      return online(() async {
        await login();
        server.setCookie = 'session_id=new-sid; HttpOnly; Path=/';
        await readUser();

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('sessionId'), 'new-sid');
        expect(await OdooSessionManager.liveSessionId(), 'new-sid');
      });
    });

    test("is not a dead session's anonymous cookie", () {
      return online(() async {
        await login();
        server.callKw = _Answer.sessionExpired;
        server.sessionInfo = _Answer.sessionExpired;

        await expectLater(readUser(), throwsA(isA<SessionEndedException>()));

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('sessionId'), 'old-sid');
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

        await SessionService.instance.logout();
        await pumpEventQueue();

        expect(server.destroyed, ['session_id=new-sid']);
        expect(server.paths, isNot(contains('/web/session/authenticate')));
      });
    });

    test('and the saved accounts it forgets', () {
      return online(() async {
        await login();
        await saveOtherAccount();

        await SessionService.instance.logout();
        await pumpEventQueue();

        expect(
          server.destroyed,
          unorderedEquals(['session_id=old-sid', 'session_id=other-sid']),
        );
      });
    });

    test('removing a saved account ends its session too', () {
      return online(() async {
        await login();
        await saveOtherAccount();

        await SessionService.instance.removeStoredAccount(0);
        await pumpEventQueue();

        expect(server.destroyed, ['session_id=other-sid']);
        expect(SessionService.instance.storedAccounts, isEmpty);
      });
    });
  });
}

OdooSession _session(String id, String database) => OdooSession(
  id: id,
  userId: 2,
  partnerId: 3,
  companyId: 1,
  allowedCompanies: const [],
  userLogin: 'event@example.com',
  userName: 'Event User',
  userLang: 'en_US',
  userTz: 'UTC',
  isSystem: false,
  dbName: database,
  serverVersion: '19',
);

enum _Answer {
  ok,
  sessionExpired,
  notFoundPage,
  notFoundJson,
  htmlOnce,
  serverError,
  unreachable,
}

class _Server {
  _Answer callKw = _Answer.ok;
  _Answer sessionInfo = _Answer.ok;

  /// Whether Odoo can reach its database, as its health page tells.
  bool healthy = true;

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
    if (path == '/web/health') {
      return http.Response(
        jsonEncode({'status': healthy ? 'pass' : 'fail'}),
        healthy ? 200 : 500,
      );
    }
    if (path == '/web/session/get_session_info') {
      return _answer(sessionInfo, {'uid': 2, 'db': 'demo'});
    }
    if (path.startsWith('/web/dataset/call_kw')) {
      final answer = callKw;
      if (answer == _Answer.htmlOnce) {
        callKw = _Answer.ok;
      }
      return _answer(answer, [
        {'id': 2},
      ], setCookie: setCookie);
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
      case _Answer.notFoundJson:
        return _json({
          'error': {
            'code': 404,
            'message': '404: Not Found',
            'data': {
              'name': 'werkzeug.exceptions.NotFound',
              'message':
                  '404 Not Found: The requested URL was not found on '
                  'the server.',
            },
          },
        });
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
            'data': {'message': 'The end date must follow the start date.'},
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
