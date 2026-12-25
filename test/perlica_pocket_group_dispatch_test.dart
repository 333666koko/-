import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show PlatformInt64, PlatformInt64Util;
import 'package:luna/models/luna_chat_models.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/screens/luna_group_chat_screen.dart';
import 'package:luna/services/luna_chat_storage.dart';
import 'package:luna/services/luna_group_chats.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/services/luna_voice.dart';
import 'package:luna/services/rust_bridge/luna_group_bridge.dart';
import 'package:luna/src/rust/api/provider_config.dart';
import 'package:luna/src/rust/frb_generated.dart';
import 'package:luna/theme/luna_appearance.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';
import 'package:luna/widgets/luna_glass_text_editor.dart';
import 'package:luna/widgets/luna_voice_widgets.dart';

import 'support/luna_test_io.dart';

const _id = 'group_pocket_dispatch';
PlatformInt64 _i(int v) => PlatformInt64Util.from(v);

ProviderConfigDto _model(bool keyed) => ProviderConfigDto(
  protocol: ApiProtocol.openAiCompatible, baseUrl: 'https://fixture.invalid/v1',
  primaryModel: 'synthetic-social', models: const [], hasApiKey: keyed,
  apiKeyPreview: '', contextLength: 262144, contextThreshold: 209715,
  reasoningEffort: ReasoningEffort.off,
);

GroupDetailsDto _details() => GroupDetailsDto(
  group: GroupSummaryDto(groupId: _id, name: '合成群聊', announcement: '', userGroupNickname: '', createdAtMs: _i(1), updatedAtMs: _i(1), memberCount: 2),
  members: [
    GroupMemberDto(cardId: PocketRole.id, nickname: '小佩', roleSummary: '', joinedAtMs: _i(1)),
    GroupMemberDto(cardId: 'ordinary', nickname: '群友', roleSummary: '', joinedAtMs: _i(1)),
  ], effectiveUserName: '你',
);

class _Api extends Fake implements RustLibApi {
  bool keyed = false;
  late PersonaLibraryDto library;
  int pendingReads = 0;
  int schedules = 0;
  int requests = 0;
  int voiceRecognitions = 0;
  final canceled = <int>[];
  final rows = <GroupMessageDto>[];
  final scheduled = Completer<GroupScheduledTurnDto>();

  @override
  PersonaLibraryDto crateApiProviderConfigLoadPersonaLibrary() => library;

  @override
  ProviderConfigDto crateApiProviderConfigLoadProviderConfig({String? cardId}) => _model(keyed);

  @override
  Future<String> crateApiVoiceTranscribeVoice({
    required String base,
    required String key,
    required String model,
    required List<int> audio,
  }) async {
    voiceRecognitions++;
    expect(base, 'https://voice.fixture.invalid/v1');
    expect(model, 'fixture-asr');
    expect(audio, [7, 9, 11]);
    return '合成转写';
  }

  GroupMessageDto row(String id, String body) => GroupMessageDto(
    position: _i(rows.length + 1), messageId: id, senderName: '我',
    content: body, mentionedCardIds: const [], isMentionAll: false,
    isSystemEvent: false, mentionsUser: false, reactions: const [], photoCount: 0,
    sentAtMs: _i(1000), localDate: '2026-12-23', localOffsetMinutes: 480,
    recalled: false,
  );

  @override
  Future<List<GroupMessageDto>> crateApiGroupChatListGroupMessages({required String groupId, PlatformInt64? beforePosition, required int limit}) async => rows.reversed.toList();

  @override
  Future<GroupMessageDto?> crateApiGroupChatLoadPendingGroupTrigger({required String groupId}) async {
    pendingReads++;
    return rows.lastOrNull;
  }

  @override
  Future<GroupMessageDto> crateApiGroupChatAppendGroupUserMessage({required String groupId, required GroupUserMessageInput message}) async {
    final next = row(message.messageId, message.content);
    rows.add(next);
    return next;
  }

  @override
  Future<GroupScheduledTurnDto> crateApiGroupChatScheduleGroupTurn({required String groupId, required String userMessageId, required List<String> mergedUserMessageIds, required bool interruptedMidWave, required int requestId}) {
    schedules++;
    return scheduled.future;
  }

  @override
  int crateApiLunaCoreStartLunaRequest() => ++requests;

  @override
  void crateApiLunaCoreCancelLunaRequest({required int id}) => canceled.add(id);

  @override
  Future<void> crateApiGroupChatObserveGroupMemory({required String groupId, required bool flush}) async {}
}

void main() {
  testWidgets('Pocket group history remains, pending auto resume is denied, and foreground loss cancels an in-flight turn', (tester) async {
    final api = _Api();
    api.rows.add(api.row('old-pending', '已提交但未获续发许可'));
    final restore = LunaRustBridge.useMockMemoryApi(api);
    final old = LunaRustBridge.personaLibrary.value;
    LunaRustBridge.personaLibrary.value = PersonaLibraryDto(
      activeCardId: old.activeCardId,
      cards: [for (final card in old.cards) if (card.id != PocketRole.id) card, PocketRole.registrationCard],
    );
    final root = Directory.systemTemp.createTempSync('pocket_group_dispatch_');
    LunaChatStorage.storageDirOverride = root.path;
    final chats = LunaGroupChats(LunaComposerDrafts());
    addTearDown(() async {
      chats.dispose();
      LunaRustBridge.personaLibrary.value = old;
      restore();
      LunaChatStorage.resetForTest();
      await root.delete(recursive: true);
    });
    chats.updateDetails(_details());
    unawaited(chats.open(_id));
    await pumpUntilIo(tester, () => chats.isReady(_id));
    await tester.pump(const Duration(seconds: 3));
    expect(chats.messagesFor(_id).single.text, '已提交但未获续发许可');
    expect(api.pendingReads, 0);
    expect(api.schedules, 0);

    bool? accepted;
    unawaited(chats.send(_id, const LunaOutgoingMessage(text: '显式提交')).then((v) => accepted = v));
    await pumpUntilIo(tester, () => accepted != null);
    expect(accepted, isTrue);
    await tester.pump(const Duration(seconds: 3));
    expect(api.schedules, 1);
    final epoch = chats.turnEpochFor(_id);
    chats.setForeground(false);
    expect(chats.turnEpochFor(_id), greaterThan(epoch));
    expect(api.canceled, isNotEmpty);
    final user = api.rows.last;
    api.scheduled.complete(GroupScheduledTurnDto(userMessage: user, plan: GroupTurnPlanDto(
      turnId: user.messageId, userMessageId: user.messageId, mode: GroupTurnMode.reactOnly,
      hot: false, speakers: const [], reactions: const [], aiStickerBudget: 0,
      interruptedMidWave: false, selfFollowup: false,
    )));
    await tester.pump();
    chats.setForeground(true);
    chats.close(_id);
    unawaited(chats.open(_id));
    await pumpUntilIo(tester, () => chats.isReady(_id));
    await tester.pump(const Duration(seconds: 3));
    expect(api.pendingReads, 0);
    expect(api.schedules, 1);
    expect(chats.messagesFor(_id).map((row) => row.text), contains('显式提交'));
  });

  testWidgets('real group composer sends without a Pocket model and allows cancellation on a small screen', (tester) async {
    final api = _Api();
    final restore = LunaRustBridge.useMockMemoryApi(api);
    final old = LunaRustBridge.personaLibrary.value;
    final appearance = LunaRustBridge.appearanceConfig.value;
    final model = LunaRustBridge.textModelFor(PocketRole.id);
    final previousModel = model.value;
    final library = api.library = PersonaLibraryDto(activeCardId: old.activeCardId,
      cards: [for (final card in old.cards) if (card.id != PocketRole.id) card, PocketRole.registrationCard]);
    LunaRustBridge.personaLibrary.value = library;
    LunaRustBridge.appearanceConfig.value = lunaDefaultAppearance.copyWith(surfaceStyle: 'standard');
    model.value = _model(false);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final root = Directory.systemTemp.createTempSync('pocket_group_composer_');
    LunaChatStorage.storageDirOverride = root.path;
    final chats = LunaGroupChats(LunaComposerDrafts());
    chats.updateDetails(_details());
    addTearDown(() async {
      chats.dispose();
      model.value = previousModel;
      LunaRustBridge.personaLibrary.value = old;
      LunaRustBridge.appearanceConfig.value = appearance;
      restore();
      LunaChatStorage.resetForTest();
      await root.delete(recursive: true);
    });
    tester.view.physicalSize = const Size(500, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(theme: buildLunaTheme(), home: LunaGroupChatScreen(details: _details(), groups: chats)));
    await pumpUntilIo(tester, () => chats.isReady(_id));
    final field = find.byType(TextField);
    final sendButton = find.byKey(LiquidGlassInputBar.sendButtonKey);
    Future<void> compose(String text) async {
      await tester.enterText(field, text);
      await tester.pumpAndSettle();
      expect(sendButton.hitTestable(), findsOneWidget);
      await tester.tap(sendButton);
    }

    await compose('无小佩模型的群消息');
    await pumpUntilIo(tester, () => api.rows.isNotEmpty && chats.messagesFor(_id).isNotEmpty);
    await tester.pump();
    expect(api.rows.single.content, '无小佩模型的群消息');
    chats.revokePocketTurn(_id);
    api.keyed = true;
    model.value = _model(true);
    // useMockMemoryApi retains the pure Dart endpoint validation fallback;
    // its reserved synthetic HTTPS endpoint is valid without any I/O.
    expect(LunaRustBridge.isLiveProviderReadyFor(PocketRole.id), isTrue);
    await compose('取消此条');
    await tester.pumpAndSettle();
    // Resize after opening to simulate the consent sheet under a narrow
    // viewport with a keyboard inset, regardless of keyboard focus policy.
    tester.view.physicalSize = const Size(320, 560);
    tester.view.viewInsets = const FakeViewPadding(bottom: 310);
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.view.resetViewInsets);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    final dialog = find.byType(LunaGlassDialog);
    expect(find.descendant(of: dialog, matching: find.textContaining('synthetic-social（https://fixture.invalid）')), findsOneWidget);
    expect(find.descendant(of: dialog, matching: find.textContaining('全局语音服务')), findsOneWidget);
    expect(tester.takeException(), isNull);
    final scrollable = find.descendant(of: dialog, matching: find.byType(Scrollable));
    expect(tester.state<ScrollableState>(scrollable).position.maxScrollExtent, greaterThan(0));
    final cancel = find.descendant(of: dialog, matching: find.text('取消'));
    await tester.ensureVisible(cancel);
    await tester.pumpAndSettle();
    expect(cancel.hitTestable(), findsOneWidget);
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(api.rows, hasLength(1));
    expect(chats.messagesFor(_id).where((message) => message.isUser), hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Pocket group separately confirms before recognition and before group send', (tester) async {
    final api = _Api()..keyed = true;
    final restore = LunaRustBridge.useMockMemoryApi(api);
    final old = LunaRustBridge.personaLibrary.value;
    final appearance = LunaRustBridge.appearanceConfig.value;
    final model = LunaRustBridge.textModelFor(PocketRole.id);
    final previousModel = model.value;
    final voice = LunaVoice.config.value;
    const channel = MethodChannel('com.luna.luna/voice');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async => switch (call.method) {
      'permission' => true,
      'finish' => Uint8List.fromList([7, 9, 11]),
      _ => null,
    });
    LunaVoice.config.value = const VoiceConfig(
      'https://voice.fixture.invalid/v1', 'not-a-key', 'fixture-tts', 'fixture-asr', {},
    );
    final library = api.library = PersonaLibraryDto(activeCardId: old.activeCardId,
      cards: [for (final card in old.cards) if (card.id != PocketRole.id) card, PocketRole.registrationCard]);
    LunaRustBridge.personaLibrary.value = library;
    LunaRustBridge.appearanceConfig.value = lunaDefaultAppearance.copyWith(surfaceStyle: 'standard');
    model.value = _model(true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final root = Directory.systemTemp.createTempSync('pocket_group_voice_');
    LunaChatStorage.storageDirOverride = root.path;
    final chats = LunaGroupChats(LunaComposerDrafts());
    chats.updateDetails(_details());
    addTearDown(() async {
      chats.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      LunaVoice.config.value = voice;
      model.value = previousModel;
      LunaRustBridge.personaLibrary.value = old;
      LunaRustBridge.appearanceConfig.value = appearance;
      restore();
      LunaChatStorage.resetForTest();
      await root.delete(recursive: true);
    });
    await tester.pumpWidget(MaterialApp(theme: buildLunaTheme(), home: LunaGroupChatScreen(details: _details(), groups: chats)));
    await pumpUntilIo(tester, () => chats.isReady(_id));
    await tester.tap(find.byKey(const ValueKey('wave')));
    await tester.pumpAndSettle();
    final gesture = await tester.startGesture(tester.getCenter(find.byType(VoiceHold)));
    await tester.pumpAndSettle();
    await gesture.up();
    // VoiceHold's busy indicator continues animating until the user answers.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    const approval = LunaGroupChatScreen.voiceRecognitionConfirmKey;
    expect(find.byKey(approval), findsOneWidget);
    expect(find.textContaining('https://voice.fixture.invalid'), findsOneWidget);
    expect(api.voiceRecognitions, 0);
    expect(api.rows, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(api.voiceRecognitions, 0);
    expect(api.rows, isEmpty);

    await tester.tap(find.text('发送'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(approval), findsOneWidget);
    await tester.tap(find.byKey(approval));
    for (var frame = 0; frame < 12 && api.voiceRecognitions == 0; frame++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pump(const Duration(milliseconds: 220));
    expect(api.voiceRecognitions, 1);
    expect(find.text('允许小佩社交回复？'), findsOneWidget);
    expect(api.rows, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(api.voiceRecognitions, 1);
    expect(api.rows, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
