import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart';
import 'package:luna/main.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/inbox_tile.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/luna_home_page.dart';
import 'package:luna/screens/luna_chat_list_screen.dart';
import 'package:luna/perlica/perlica_screen.dart';
import 'package:luna/screens/moments_screen.dart';
import 'package:luna/screens/settings_screen.dart';

class _SpyPocketBridge extends PerlicaPocketBridge {
  int statusCalls = 0;

  @override
  Future<Map<String, Object?>> status() async {
    statusCalls++;
    return <String, Object?>{
      'configured': false,
      'provider': '',
      'endpoint': '',
      'model': '',
      'revision': '',
      'history': false,
      'recall': false,
      'initiative': false,
    };
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const vault = MethodChannel('com.luna.luna/vault');
  const pocketChannel = MethodChannel('com.luna.luna/perlica_pocket');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var agreementVersion = 1;
  const pocketBuild = bool.fromEnvironment(
    'PERLICA_POCKET',
    defaultValue: false,
  );

  setUp(() {
    agreementVersion = 1;
    messenger.setMockMethodCallHandler(vault, (call) async {
      if (call.method == 'loadAgreementVersion') return agreementVersion;
      throw MissingPluginException();
    });
    messenger.setMockMethodCallHandler(pocketChannel, (call) async {
      if (call.method == 'status') {
        return <String, Object?>{
          'configured': false,
          'provider': '',
          'endpoint': '',
          'model': '',
          'revision': '',
          'history': false,
          'recall': false,
          'initiative': false,
        };
      }
      throw MissingPluginException();
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(vault, null);
    messenger.setMockMethodCallHandler(pocketChannel, null);
  });

  testWidgets(
    '未同意启动隐私协议时不读取小佩配置',
    (tester) async {
      agreementVersion = 0;
      final bridge = _SpyPocketBridge();
      final pocket = PerlicaPocketController(bridge: bridge);
      await tester.pumpWidget(LunaApp(perlicaPocket: pocket));
      await tester.pump(const Duration(seconds: 3));
      expect(bridge.statusCalls, 0);
      expect(pocket.status, '未初始化');
      await tester.pumpWidget(const SizedBox.shrink());
      pocket.dispose();
    },
  );

  testWidgets(
    'LunaApp keeps the injected pocket dormant until the agreement gate enters',
    (tester) async {
      final bridge = _SpyPocketBridge();
      final pocket = PerlicaPocketController(bridge: bridge);
      await tester.pumpWidget(LunaApp(perlicaPocket: pocket));
      await tester.pumpAndSettle();

      // StartupAgreement is already accepted by the mocked local record, so
      // the app initializes exactly once and performs only a local status read.
      expect(bridge.statusCalls, 1);
      expect(pocket.configured, isFalse);
      expect(pocket.ready, isFalse);
      expect(pocket.status, '未配置（离线）');

      await tester.pumpWidget(const SizedBox.shrink());
      pocket.dispose();
    },
  );

  testWidgets('background遮蔽不会发送，恢复只重新读取本机状态', (tester) async {
    final bridge = _SpyPocketBridge();
    final pocket = PerlicaPocketController(bridge: bridge);
    await tester.pumpWidget(LunaApp(perlicaPocket: pocket));
    await tester.pumpAndSettle();
    expect(bridge.statusCalls, 1);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(pocket.status, '后台暂停');

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    // resume() revalidates local state, but does not invoke chat/provider.
    expect(bridge.statusCalls, 2);

    await tester.pumpWidget(const SizedBox.shrink());
    pocket.dispose();
  });

  testWidgets('injected pocket is reachable from the real inbox tile and tabs remain usable',
      (tester) async {
    final pocket = PerlicaPocketController(bridge: _SpyPocketBridge());
    await tester.pumpWidget(LunaApp(perlicaPocket: pocket));
    await tester.pumpAndSettle();
    expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
    expect(find.byKey(PerlicaInboxTile.tileKey), findsOneWidget);

    await tester.tap(find.byKey(PerlicaInboxTile.tileKey));
    await tester.pumpAndSettle();
    expect(find.byKey(PocketChat.screenKey), findsOneWidget);

    await tester.state<NavigatorState>(find.byType(Navigator)).maybePop();
    await tester.pumpAndSettle();
    expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
    await tester.tap(find.byKey(LunaHomePage.tabMomentsKey));
    await tester.pumpAndSettle();
    expect(find.byKey(MomentsScreen.screenKey), findsOneWidget);
    await tester.tap(find.byKey(LunaHomePage.tabMeKey));
    await tester.pumpAndSettle();
    expect(find.byKey(SettingsScreen.screenKey), findsOneWidget);
    await tester.tap(find.byKey(LunaHomePage.tabLunaKey));
    await tester.pumpAndSettle();
    expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    pocket.dispose();
  });

  testWidgets('无注入构建身份选择正确的小佩入口', (tester) async {
    await tester.pumpWidget(const LunaApp());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(PerlicaInboxTile.tileKey));
    await tester.pumpAndSettle();
    if (pocketBuild) {
      expect(find.byKey(PocketChat.screenKey), findsOneWidget);
      expect(find.byKey(PerlicaScreen.screenKey), findsNothing);
    } else {
      expect(find.byKey(PerlicaScreen.screenKey), findsOneWidget);
      expect(find.byKey(PocketChat.screenKey), findsNothing);
    }
  });
}
