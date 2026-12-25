import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show PlatformInt64;
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/luna_home_page.dart';
import 'package:luna/main.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/perlica/pocket_role_hub.dart';
import 'package:luna/perlica/pocket_settings.dart';
import 'package:luna/screens/luna_chat_list_screen.dart';
import 'package:luna/screens/luna_group_editor_screen.dart';
import 'package:luna/screens/settings_screen.dart';
import 'package:luna/screens/startup_agreement.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/src/rust/api/group_chat.dart' show GroupSummaryDto;
import 'package:luna/src/rust/api/moments.dart' show MomentDto;
import 'package:luna/src/rust/api/proactive.dart' show ProactiveGroupConfigDto;
import 'package:luna/src/rust/api/provider_config.dart';
import 'package:luna/src/rust/frb_generated.dart' show RustLibApi;
import 'package:luna/theme/luna_appearance.dart';

const _previewDir = String.fromEnvironment('POCKET_PREVIEW_DIR');
const _fontPath = '/system/fonts/NotoSansCJK-Regular.ttc';
const _boundaryKey = Key('native_pocket_layout_preview_boundary');
const _size = Size(390, 844);
const _meFile = '01-me.png';
const _privateFile = '02-pocket-private-model.png';
const _hubFile = '03-pocket-role-center.png';
const _groupFile = '04-group-role-picker.png';
const _fileNames = [_meFile, _privateFile, _hubFile, _groupFile];

class _PreviewNativeApi extends Fake implements RustLibApi {
  _PreviewNativeApi(this.library);

  final PersonaLibraryDto library;

  @override
  String crateApiLunaCoreEngineStatus() => 'preview;${PocketRole.atomicCapability}';

  @override
  PersonaLibraryDto crateApiProviderConfigLoadPersonaLibrary() => library;

  @override
  ProviderConfigDto crateApiProviderConfigLoadProviderConfig({String? cardId}) =>
      const ProviderConfigDto(
        protocol: ApiProtocol.openAiCompatible,
        baseUrl: '',
        primaryModel: '',
        models: [],
        hasApiKey: false,
        apiKeyPreview: '',
        contextLength: 262144,
        contextThreshold: 209715,
        reasoningEffort: ReasoningEffort.off,
      );

  @override
  Future<String> crateApiGroupChatGetUserNickname() async => '';

  @override
  Future<String> crateApiGroupChatGetUserGender() async => '';

  @override
  Future<List<GroupSummaryDto>> crateApiGroupChatListChatGroups() async => [];

  @override
  Future<List<MomentDto>> crateApiMomentsMomentsBefore({
    PlatformInt64? before,
  }) async => [];

  @override
  Future<List<ProactiveGroupConfigDto>>
  crateApiProactiveListProactiveGroupConfigs({
    required PlatformInt64 nowMs,
    required int localOffsetMinutes,
  }) async => [];
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder.hitTestable());
  await tester.pumpAndSettle();
}

Future<void> _pop(WidgetTester tester) async {
  await tester.state<NavigatorState>(find.byType(Navigator).first).maybePop();
  await tester.pumpAndSettle();
}

Future<Uint8List> _capture(WidgetTester tester) async {
  expect(tester.takeException(), isNull);
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_boundaryKey),
  );
  expect(boundary.size, _size);
  expect(boundary.debugNeedsPaint, isFalse);
  final bytes = await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      return png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
    } finally {
      image.dispose();
    }
  });
  return bytes!;
}

void main() {
  testWidgets(
    'capture opt-in Pocket layout previews from production Flutter routes',
    (tester) async {
      final directory = Directory(_previewDir);
      final targets = {
        for (final name in _fileNames)
          name: File.fromUri(directory.uri.resolve(name)),
      };
      await tester.runAsync(() async {
        if (!await directory.exists()) {
          throw StateError('POCKET_PREVIEW_DIR must be an existing directory.');
        }
        for (final target in targets.values) {
          final type = await FileSystemEntity.type(
            target.path,
            followLinks: false,
          );
          if (type != FileSystemEntityType.notFound) {
            throw StateError('Preview output already exists: ${target.path}');
          }
        }
        // Replace the Flutter test font and load the normal Android Material
        // family alias as well, without changing the real app's theme.
        final font = await File(_fontPath).readAsBytes();
        await ui.loadFontFromList(font, fontFamily: 'Ahem');
        await ui.loadFontFromList(font, fontFamily: 'Roboto');
      });
      expect(tester.takeException(), isNull);

      final original = LunaRustBridge.appearanceConfig.value;
      LunaRustBridge.appearanceConfig.value = lunaDefaultAppearance.copyWith(
        surfaceStyle: 'standard',
        themeMode: 'light',
      );
      addTearDown(() => LunaRustBridge.appearanceConfig.value = original);
      final luna = LunaRustBridge.personaLibrary.value.cards.firstWhere(
        (card) => card.isDefault,
      );
      final native = _PreviewNativeApi(
        PersonaLibraryDto(
          activeCardId: luna.id,
          cards: [luna, PocketRole.registrationCard],
        ),
      );
      addTearDown(LunaRustBridge.useMockPocketRoleApi(native));

      const vault = MethodChannel('com.luna.luna/vault');
      const pocketChannel = MethodChannel(PerlicaPocketBridge.channelName);
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(vault, (call) async {
        if (call.method == 'loadAgreementVersion') {
          return LunaStartupAgreement.version;
        }
        throw MissingPluginException();
      });
      messenger.setMockMethodCallHandler(pocketChannel, (call) async {
        if (call.method != 'status') {
          fail('Unexpected native Pocket method: ${call.method}');
        }
        return const <String, Object?>{
          'configured': false,
          'provider': '',
          'endpoint': '',
          'model': '',
          'revision': '',
          'history': false,
          'recall': false,
          'initiative': false,
        };
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(vault, null);
        messenger.setMockMethodCallHandler(pocketChannel, null);
      });

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = _size;
      tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
      tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 24);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetPadding);
      addTearDown(tester.view.resetViewPadding);
      tester.binding.platformDispatcher.localeTestValue = const Locale(
        'zh',
        'CN',
      );
      addTearDown(tester.binding.platformDispatcher.clearLocaleTestValue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

      final previousPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final pocket = PerlicaPocketController();
      final previews = <String, Uint8List>{};
      try {
        await tester.pumpWidget(
          RepaintBoundary(key: _boundaryKey, child: LunaApp(perlicaPocket: pocket)),
        );
        await tester.pumpAndSettle();
        expect(find.byType(LunaHomePage), findsOneWidget);

        await _tap(tester, find.byKey(LunaHomePage.tabMeKey));
        final privateEntry = find.byKey(SettingsScreen.pocketPrivateEntryKey);
        final roleEntry = find.byKey(SettingsScreen.pocketRoleEntryKey);
        expect(privateEntry.hitTestable(), findsOneWidget);
        expect(roleEntry.hitTestable(), findsOneWidget);
        previews[_meFile] = await _capture(tester);

        await _tap(tester, privateEntry);
        expect(find.byKey(PocketSettings.screenKey), findsOneWidget);
        expect(pocket.configured, isFalse);
        for (final key in [
          PocketSettings.endpointKey,
          PocketSettings.providerKey,
          PocketSettings.apiKey,
          PocketSettings.modelKey,
        ]) {
          final field = find.byKey(key).hitTestable();
          expect(field, findsOneWidget);
          expect(tester.widget<TextField>(field).controller!.text, isEmpty);
        }
        previews[_privateFile] = await _capture(tester);
        await _pop(tester);

        await _tap(tester, roleEntry);
        expect(find.byKey(PocketRoleHub.screenKey), findsOneWidget);
        previews[_hubFile] = await _capture(tester);
        await _pop(tester);

        await _tap(tester, find.byKey(LunaHomePage.tabLunaKey));
        await _tap(tester, find.byKey(LunaChatListScreen.plusButtonKey));
        await _tap(tester, find.text('发起群聊'));
        expect(find.byKey(LunaGroupEditorScreen.screenKey), findsOneWidget);
        final pocketRole = find.byKey(LunaGroupEditorScreen.roleKey(PocketRole.id));
        expect(pocketRole.hitTestable(), findsOneWidget);
        expect(
          find.byKey(LunaGroupEditorScreen.roleKey(luna.id)).hitTestable(),
          findsOneWidget,
        );
        await _tap(tester, pocketRole);
        expect(tester.widget<Semantics>(pocketRole).properties.selected, isTrue);
        previews[_groupFile] = await _capture(tester);
      } finally {
        try {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        } finally {
          pocket.dispose();
          debugDefaultTargetPlatformOverride = previousPlatform;
        }
      }

      await tester.runAsync(() async {
        for (final entry in previews.entries) {
          final file = targets[entry.key]!;
          await file.create(exclusive: true);
          await file.writeAsBytes(entry.value, mode: FileMode.append, flush: true);
        }
      });
      expect(tester.takeException(), isNull);
    },
    skip: !_previewDir.startsWith('/'),
  );
}
