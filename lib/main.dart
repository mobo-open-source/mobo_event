import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mobo_event/features/splash/splash_screen.dart';
import 'package:mobo_event/core/theme/app_theme.dart';
import 'package:mobo_event/core/theme/theme_provider.dart';
import 'package:mobo_event/features/event/services/event_detailed_services.dart';
import 'package:mobo_event/features/home/services/home_services.dart';
import 'package:mobo_event/features/questions/providers/questions_provider.dart';
import 'package:mobo_event/features/questions/services/question_service.dart';
import 'package:mobo_event/features/registration/services/registration_services.dart';
import 'package:mobo_event/features/schedule_activity/provider/event_activity_provider.dart';
import 'package:mobo_event/features/schedule_activity/services/event_activity_services.dart';
import 'package:mobo_event/features/scheduler/provider/mail_scheduler_provider.dart';
import 'package:mobo_event/features/scheduler/services/mail_scheduler_services.dart';
import 'package:provider/provider.dart';
import 'core/const/keys/global_keys.dart';
import 'core/network/device_user_agent.dart';
import 'core/providers/logout_view_model.dart';
import 'core/routing/page_transition.dart';
import 'core/routing/unfocus_observer.dart';
import 'core/services/event_access_rights.dart';
import 'core/services/odoo_session_manager.dart';
import 'core/services/session_service.dart';
import 'features/company/providers/company_provider.dart';
import 'features/event/provider/event_detailed_provider.dart';
import 'features/home/providers/home_provider.dart';
import 'features/login/pages/server_setup_screen.dart';
import 'features/login/providers/login_provider.dart';
import 'features/profile/providers/profile_provider.dart';
import 'features/registration/provider/registration_provider.dart';
import 'features/review/services/review_service.dart';
import 'features/settings/providers/settings_provider.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Before the first request, so Odoo's Devices list names this phone.
  await DeviceUserAgent.init();
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => SettingsProvider()),
        ChangeNotifierProvider(create: (_) => ThemeProvider()),
        ChangeNotifierProvider(create: (_) => ProfileProvider()),
        ChangeNotifierProvider(create: (_) => LogoutViewModel()),

        // What the signed-in account may create, edit and delete — read by
        // every screen that offers one of those actions.
        ChangeNotifierProvider<AccessRights>.value(
          value: AccessRights.instance,
        ),
        ChangeNotifierProvider(
          create: (_) => HomeProvider(services: HomeServices()),
        ),
        ChangeNotifierProvider(
          create: (_) =>
              EventActivityProvider(services: EventActivityServices()),
        ),
        ChangeNotifierProvider(
          create: (_) =>
              EventDetailedProvider(services: EventDetailedServices()),
        ),
        ChangeNotifierProvider(
          create: (_) =>
              MailSchedulerProvider(services: MailSchedulerServices()),
        ),
        ChangeNotifierProvider(
          create: (_) => QuestionsProvider(services: QuestionService()),
        ),
        ChangeNotifierProvider(
          create: (_) => RegistrationProvider(services: RegistrationServices()),
        ),

        ChangeNotifierProvider<LoginProvider>(create: (_) => LoginProvider()),
        ChangeNotifierProvider<SessionService>.value(
          value: SessionService.instance,
        ),

        ChangeNotifierProvider(
          create: (_) {
            final p = CompanyProvider();
            p.initialize();
            return p;
          },
        ),
      ],
      child: const MyApp(),
    ),
  );
}

/// Root widget: sets up the theme, the providers and the first screen.
class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> with WidgetsBindingObserver {
  bool _wasBackgrounded = false;

  @override
  void initState() {
    super.initState();
    OdooSessionManager.onSessionEnded = _onSessionEnded;
    WidgetsBinding.instance.addObserver(this);

    // Track app open for review system after a delay to ensure activity is ready
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future.delayed(const Duration(seconds: 2), () {
        ReviewService().trackAppOpen();
      });
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    OdooSessionManager.onSessionEnded = null;
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) _wasBackgrounded = true;
    if (state == AppLifecycleState.resumed && _wasBackgrounded) {
      _wasBackgrounded = false;
      // The session may have been ended in Odoo while the app was away
      // (Preferences → Devices → Log out); land on the server screen now
      // rather than at the next refresh.
      unawaited(OdooSessionManager.verifySession());
    }
  }

  /// The server ended the session (Odoo's Preferences → Devices → Log out, a
  /// password change, `db_name` moving to another database): sign out of
  /// that account and open the server screen with the reason.
  ///
  /// The same steps as the logout dialog, except the server-side end (the
  /// server already did it) and the other saved accounts, which stay.
  Future<void> _onSessionEnded() async {
    final context = navigatorKey.currentContext;
    if (context != null && context.mounted) {
      context.read<HomeProvider>().clearProvider();
    }
    await OdooSessionManager.logout();

    final navigator = navigatorKey.currentState;
    final navigatorContext = navigatorKey.currentContext;
    if (navigator == null ||
        navigatorContext == null ||
        !navigatorContext.mounted) {
      return;
    }
    navigator.pushAndRemoveUntil(
      dynamicRoute(
        navigatorContext,
        const ServerSetupScreen(
          initialError: SessionEndedException.userMessage,
        ),
      ),
      (_) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<ThemeProvider>(
      builder: (context, provider, child) {
        return MaterialApp(
          navigatorKey: navigatorKey,
          navigatorObservers: [UnfocusOnPushObserver()],
          scaffoldMessengerKey: scaffoldMessengerKey,
          title: 'mobo events',
          theme: AppTheme.lightTheme,
          darkTheme: AppTheme.darkTheme,
          themeMode: provider.themeMode,
          debugShowCheckedModeBanner: false,
          builder: (context, child) => GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
            child: child,
          ),
          home: const SplashScreen(),
        );
      },
    );
  }
}
