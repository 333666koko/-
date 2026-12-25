import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/luna_home_page.dart';
import 'package:luna/main.dart';
import 'package:luna/screens/luna_chat_list_screen.dart';
import 'package:luna/screens/moments_screen.dart';
import 'package:luna/screens/settings_screen.dart';
import 'package:luna/perlica/inbox_tile.dart';
import 'package:luna/perlica/perlica_screen.dart';
import 'package:luna/screens/startup_agreement.dart';
import 'package:luna/widgets/luna_page_route.dart';
import 'package:luna/widgets/luna_floating_navigation_dock.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const vault = MethodChannel('com.luna.luna/vault');

  setUp(() {
    messenger.setMockMethodCallHandler(vault, (call) async {
      if (call.method == 'loadAgreementVersion') {
        return LunaStartupAgreement.version;
      }
      throw MissingPluginException();
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(vault, null));

  testWidgets('dedicated Perlica inbox row opens its native Luna route', (
    WidgetTester tester,
  ) async {
    var opened = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PerlicaInboxTile(
            key: PerlicaInboxTile.tileKey,
            onTap: () {
              opened = true;
              Navigator.of(
                tester.element(find.byKey(PerlicaInboxTile.tileKey)),
              ).push<void>(
                LunaGlassPageRoute<void>(builder: (_) => const PerlicaScreen()),
              );
            },
            ink: Colors.black87,
            accent: const Color(0xFF8A6CA8),
            isLight: true,
            showDivider: false,
          ),
        ),
      ),
    );

    expect(find.text('小佩 · 电脑 V3'), findsOneWidget);
    expect(find.text('电脑会话'), findsOneWidget);
    expect(find.text('非在线状态'), findsNothing);

    await tester.tap(find.byKey(PerlicaInboxTile.tileKey));
    await tester.pumpAndSettle();

    expect(opened, isTrue);
    expect(find.byKey(PerlicaScreen.screenKey), findsOneWidget);
  });

  testWidgets(
    'real Luna home opens Perlica, returns, and keeps all home tabs',
    (WidgetTester tester) async {
      await tester.pumpWidget(const LunaApp());
      await tester.pumpAndSettle();

      expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
      expect(find.byKey(PerlicaInboxTile.tileKey), findsOneWidget);
      expect(find.byKey(LunaChatListScreen.plusButtonKey), findsOneWidget);
      expect(find.byKey(LunaFloatingNavigationDock.dockKey), findsOneWidget);

      await tester.tap(find.byKey(PerlicaInboxTile.tileKey));
      await tester.pumpAndSettle();
      expect(find.byKey(PerlicaScreen.screenKey), findsOneWidget);

      await tester.state<NavigatorState>(find.byType(Navigator)).maybePop();
      await tester.pumpAndSettle();
      expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
      expect(find.byKey(PerlicaInboxTile.tileKey), findsOneWidget);

      await tester.tap(find.byKey(LunaHomePage.tabMomentsKey));
      await tester.pumpAndSettle();
      expect(find.byKey(MomentsScreen.screenKey), findsOneWidget);
      await tester.tap(find.byKey(LunaHomePage.tabMeKey));
      await tester.pumpAndSettle();
      expect(find.byKey(SettingsScreen.screenKey), findsOneWidget);
      await tester.tap(find.byKey(LunaHomePage.tabLunaKey));
      await tester.pumpAndSettle();
      expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
      expect(find.byKey(LunaChatListScreen.plusButtonKey), findsOneWidget);
      expect(find.byKey(LunaFloatingNavigationDock.dockKey), findsOneWidget);
    },
  );
}
