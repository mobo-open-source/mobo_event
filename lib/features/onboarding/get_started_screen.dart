import 'dart:io';
import 'dart:math' as math;
import 'package:carousel_slider/carousel_slider.dart';
import 'package:dots_indicator/dots_indicator.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/app_entry.dart';
import '../../core/const/app_colors.dart';
import '../../core/utils/screen_layout.dart';

/// Welcome carousel shown the first time the app is opened.
class GetStartedScreen extends StatefulWidget {
  const GetStartedScreen({super.key});

  @override
  State<GetStartedScreen> createState() => _GetStartedScreenState();
}

class _GetStartedScreenState extends State<GetStartedScreen> {
  /// Get image path based on platform
  String _getImagePath(String baseName) {
    if (Platform.isIOS) {
      return 'assets/images/ios/0$baseName.png';
    }
    return 'assets/images/android/$baseName.jpg';
  }

  /// Onboarding data
  late final List<Map<String, String>> onboardingData = [
    {
      'image': _getImagePath('1'),
      'title': 'Manage events activities easily.',
      'description':
          'Centralize events, registrations, and attendees with ease.',
    },
    {
      'image': _getImagePath('2'),
      'title': 'Track event registrations and tickets.',
      'description':
          'Monitor event performance, attendance trends, and ticket sales to make smarter management decisions.',
    },
    {
      'image': _getImagePath('3'),
      'title': 'Attendees and event orders made easy.',
      'description':
          'Manage all events, sessions, and registrations in one organized place.',
    },
  ];

  int currentIndex = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Decode the slides up front so autoplay never shows a blank page.
    for (final data in onboardingData) {
      precacheImage(AssetImage(data['image']!), context, onError: (_, _) {});
    }
  }

  /// Mark get started screen as seen
  Future<void> _markGetStartedSeen() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('hasSeenGetStarted', true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final size = MediaQuery.of(context).size;
    final width = size.width;
    final height = size.height;

    final isSmallMobile = width < 400;
    final isTablet = width >= 600 && width < 1024;
    final isDesktop = width >= 1024;

    return Scaffold(
      backgroundColor: Colors.black,
      body: LayoutBuilder(
        builder: (context, constraints) {
          // A phone on its side is far too short for the picture above the
          // copy, so the picture becomes the backdrop and the copy is one
          // centred, scrollable column over it.
          if (context.isLandscape && context.isShortScreen) {
            return Stack(
              children: [
                _buildCarousel(
                  theme,
                  isDark,
                  constraints.maxHeight,
                  constraints.maxWidth,
                  isDesktop: false,
                  fillPane: true,
                ),
                SafeArea(
                  child: LayoutBuilder(
                    builder: (context, safe) => SingleChildScrollView(
                      // Translucent so a horizontal swipe still reaches the
                      // slides underneath.
                      hitTestBehavior: HitTestBehavior.translucent,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 24,
                        vertical: 16,
                      ),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minHeight: math.max(0, safe.maxHeight - 32),
                        ),
                        child: ConstrainedContent(
                          maxWidth: 480,
                          alignment: Alignment.center,
                          child: _buildContent(
                            theme,
                            isDark,
                            isDesktop: false,
                            compact: true,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
          }

          if (isDesktop) {
            return Row(
              children: [
                Expanded(
                  flex: 5,
                  child: _buildCarousel(
                    theme,
                    isDark,
                    constraints.maxHeight,
                    constraints.maxWidth * 0.55,
                    isDesktop: true,
                  ),
                ),
                Expanded(
                  flex: 4,
                  child: Container(
                    color: Colors.black,
                    child: Center(
                      child: SingleChildScrollView(
                        padding: EdgeInsets.symmetric(
                          horizontal: constraints.maxWidth > 1400 ? 80 : 60,
                          vertical: 40,
                        ),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 500),
                          child: _buildContent(theme, isDark, isDesktop: true),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
          } else if (isTablet) {
            return Column(
              children: [
                Expanded(
                  flex: 55,
                  child: _buildCarousel(
                    theme,
                    isDark,
                    constraints.maxHeight * 0.55,
                    constraints.maxWidth,
                    isDesktop: false,
                  ),
                ),
                Expanded(
                  flex: 45,
                  child: Container(
                    width: double.infinity,
                    color: Colors.black,
                    child: Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 48,
                          vertical: 32,
                        ),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 600),
                          child: _buildContent(theme, isDark, isDesktop: false),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
          } else {
            return Stack(
              children: [
                _buildCarousel(theme, isDark, height, width, isDesktop: false),
                SafeArea(
                  child: Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: isSmallMobile ? 24 : 40,
                      vertical: isSmallMobile ? 20 : 40,
                    ),
                    child: Column(
                      children: [
                        const Spacer(),
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _buildContent(theme, isDark, isDesktop: false),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            );
          }
        },
      ),
    );
  }

  Widget _buildCarousel(
    ThemeData theme,
    bool isDark,
    double height,
    double width, {
    required bool isDesktop,
    bool fillPane = false,
  }) {
    return SizedBox(
      height: height,
      width: width,
      child: CarouselSlider(
        options: CarouselOptions(
          height: height,
          autoPlay: true,
          autoPlayInterval: const Duration(seconds: 4),
          enlargeCenterPage: false,
          viewportFraction: 1.0,
          onPageChanged: (index, reason) {
            setState(() {
              currentIndex = index;
            });
          },
        ),
        items: onboardingData.map((data) {
          return Container(
            width: width,
            height: height,
            color: theme.primaryColor,
            child: Stack(
              children: [
                if (fillPane)
                  // The artwork is a tall portrait collage, so in a short
                  // window it is cropped to a band rather than squeezed.
                  Positioned.fill(
                    child: Image.asset(
                      data['image']!,
                      fit: BoxFit.cover,
                      // Mid-image: the first slide's own "Welcome" heading
                      // sits at the very top and would collide with the copy.
                      alignment: const Alignment(0, -0.1),
                    ),
                  )
                else
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: Image.asset(
                      data['image']!,
                      width: width,
                      fit: BoxFit.fitWidth,
                      alignment: Alignment.topCenter,
                    ),
                  ),
                Container(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Colors.black.withValues(alpha: fillPane ? 0.55 : 0.3),
                        Colors.black.withValues(alpha: fillPane ? 0.7 : 0.6),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildContent(
    ThemeData theme,
    bool isDark, {
    required bool isDesktop,
    bool compact = false,
  }) {
    final fontSize = compact ? 22.0 : (isDesktop ? 24.0 : 28.0);
    final descSize = compact ? 13.0 : (isDesktop ? 14.0 : 16.0);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Text(
          onboardingData[currentIndex]['title']!,
          textAlign: TextAlign.center,
          style: GoogleFonts.manrope(
            fontSize: fontSize,
            fontWeight: FontWeight.bold,
            color: Colors.white,
            height: 1.3,
            letterSpacing: -0.5,
            shadows: const [
              Shadow(
                offset: Offset(0, 2),
                blurRadius: 4,
                color: Colors.black54,
              ),
            ],
          ),
        ),
        SizedBox(height: compact ? 8 : (isDesktop ? 10 : 15)),
        Text(
          onboardingData[currentIndex]['description']!,
          textAlign: TextAlign.center,
          style: GoogleFonts.manrope(
            fontSize: descSize,
            color: Colors.white.withValues(alpha: 0.8),
            height: compact ? 1.5 : 1.6,
            letterSpacing: 0.1,
            shadows: const [
              Shadow(
                offset: Offset(0, 1),
                blurRadius: 2,
                color: Colors.black54,
              ),
            ],
          ),
        ),
        SizedBox(height: compact ? 20 : (isDesktop ? 30 : 40)),
        SizedBox(
          width: double.infinity,
          height: compact ? 45 : (isDesktop ? 45 : 55),
          child: ElevatedButton(
            onPressed: () async {
              await _markGetStartedSeen();
              if (!mounted) return;
              Navigator.pushAndRemoveUntil(
                context,
                MaterialPageRoute(builder: (_) => const AppEntry()),
                (route) => false,
              );
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: primaryColor,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
              elevation: 0,
              shadowColor: primaryColor.withValues(alpha: 0.3),
            ),
            child: Text(
              'Get Started',
              style: GoogleFonts.manrope(
                fontSize: isDesktop ? 18 : 17,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.3,
              ),
            ),
          ),
        ),
        SizedBox(height: compact ? 12 : (isDesktop ? 15 : 20)),
        DotsIndicator(
          dotsCount: onboardingData.length,
          position: currentIndex,
          decorator: DotsDecorator(
            activeColor: Colors.white,
            color: Colors.white.withValues(alpha: 0.4),
            size: Size.square(isDesktop ? 6.0 : 8.0),
            activeSize: Size(isDesktop ? 12.0 : 16.0, isDesktop ? 6.0 : 8.0),
            activeShape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(5),
            ),
          ),
        ),
        SizedBox(height: compact ? 0 : (isDesktop ? 10 : 20)),
      ],
    );
  }
}
