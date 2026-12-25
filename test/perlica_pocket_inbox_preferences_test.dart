import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/models/luna_chat_models.dart';
import 'package:luna/perlica/inbox_tile.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_inbox_preferences.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/perlica/pocket_role_hub.dart';
import 'package:luna/screens/luna_chat_list_screen.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/src/rust/api/provider_config.dart';
import 'package:luna/theme/luna_theme.dart';

class _MemoryStore implements PocketInboxPreferenceStore {
  PocketInboxDisplayOptions value = const PocketInboxDisplayOptions();
  final writes = <PocketInboxDisplayOptions>[];
  bool failRead = false;
  bool failWrite = false;
  Completer<bool>? pendingWrite;

  @override
  Future<PocketInboxDisplayOptions> read() async {
    if (failRead) throw StateError('synthetic read error');
    return value;
  }

  @override
  Future<bool> write(PocketInboxDisplayOptions options) async {
    writes.add(options);
    final pending = pendingWrite;
    if (failWrite || (pending != null && !await pending.future)) return false;
    value = options;
    return true;
  }
}

class _VisibleController extends PerlicaPocketController {
  bool permitsHistory = false;
  bool available = true;
  int reads = 0;
  List<PocketTurn> visible = const [];

  @override
  bool get historyEnabled => permitsHistory;

  @override
  bool get ready => available;

  @override
  List<PocketTurn> get turns {
    reads++;
    return visible;
  }

  void refresh() => notifyListeners();
}

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;

  test('scope contains only two booleans; reopen never creates activity data', () async {
    final store = _MemoryStore();
    final preferences = PocketInboxPreferences(store: store);
    expect(PocketInboxPreferences.scope, 'perlica.pocket');
    expect(preferences.pinned, isFalse);
    expect(preferences.showActivity, isFalse);
    expect(await preferences.setPinned(true), isFalse);
    await preferences.initialize();
    expect(store.writes, isEmpty);
    expect(await preferences.setPinned(true), isTrue);
    expect(await preferences.setShowActivity(true), isTrue);
    preferences.dispose();

    final reopened = PocketInboxPreferences(store: store);
    addTearDown(reopened.dispose);
    await reopened.initialize();
    expect(reopened.pinned, isTrue);
    expect(reopened.showActivity, isTrue);
    expect(store.writes.length, 2);
    expect(await reopened.setPinned(false), isTrue);
    expect(reopened.showActivity, isTrue);
  });

  test('display read is lazy and requires owner, history, readiness and consent', () async {
    final preferences = PocketInboxPreferences(store: _MemoryStore());
    addTearDown(preferences.dispose);
    await preferences.initialize();
    int reads = 0;
    PocketChatListEntry project({bool owner = true, bool ready = true, bool history = true}) =>
        PocketChatListEntry.project(
          isCurrentOwner: owner,
          controllerReady: ready,
          historyEnabled: history,
          preferences: preferences,
          visibleTimestamps: () {
            reads++;
            return [0, 250, -1, 1, 400, 253402300800000];
          },
        );
    expect(project().lastActivityAtMs, isNull);
    await preferences.setPinned(true);
    expect(project().isPinned, isTrue);
    expect(project().lastActivityAtMs, isNull);
    expect(reads, 0);
    await preferences.setShowActivity(true);
    expect(project(owner: false).isPinned, isFalse);
    expect(project(owner: false).lastActivityAtMs, isNull);
    expect(project(ready: false).lastActivityAtMs, isNull);
    expect(project(history: false).lastActivityAtMs, isNull);
    expect(reads, 0);
    expect(project().lastActivityAtMs, 400);
    expect(reads, 1);
  });

  test('read/write errors fail closed, never replay; revoke hides pending activity', () async {
    final store = _MemoryStore()..failRead = true;
    final preferences = PocketInboxPreferences(store: store);
    addTearDown(preferences.dispose);
    await preferences.initialize();
    expect(preferences.ready, isFalse);
    expect(await preferences.setShowActivity(true), isFalse);
    expect(store.writes, isEmpty);

    store.failRead = false;
    await preferences.initialize();
    final show = store.pendingWrite = Completer<bool>();
    final enable = preferences.setShowActivity(true);
    expect(preferences.showActivity, isFalse);
    expect(await preferences.setPinned(true), isFalse);
    show.complete(true);
    expect(await enable, isTrue);
    expect(preferences.showActivity, isTrue);

    final hide = store.pendingWrite = Completer<bool>();
    final disable = preferences.setShowActivity(false);
    expect(preferences.showActivity, isFalse);
    hide.complete(false);
    expect(await disable, isFalse);
    expect(preferences.ready, isFalse);
    expect(preferences.showActivity, isFalse);
    expect(store.writes.length, 2);
    // A failed revocation remains hidden even if re-reading the native store
    // reports its old affirmative state. Never replay automatically.
    store.pendingWrite = null;
    await preferences.initialize();
    expect(preferences.ready, isTrue);
    expect(preferences.showActivity, isFalse);
    expect(preferences.activityDisableUnconfirmed, isTrue);
    expect(await preferences.setPinned(true), isFalse);
    expect(await preferences.setShowActivity(true), isFalse);
    expect(store.writes.length, 2);
    expect(await preferences.setShowActivity(false), isTrue);
    expect(preferences.showActivity, isFalse);
    expect(preferences.activityDisableUnconfirmed, isFalse);
  });

  test('native channel contract is exact and rejects malformed data', () async {
    const channel = MethodChannelPocketInboxPreferenceStore.channel;
    Object response = {'pinned': true, 'showActivity': false};
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return response;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final preferences = PocketInboxPreferences();
    addTearDown(preferences.dispose);
    await preferences.initialize();
    expect(calls.single.method, 'read');
    expect(calls.single.arguments, isEmpty);
    expect(preferences.pinned, isTrue);
    response = {'ok': true};
    expect(await preferences.setShowActivity(true), isTrue);
    expect(calls.last.method, 'write');
    expect(calls.last.arguments, {'pinned': true, 'showActivity': true});
    response = {'ok': true, 'extra': 'synthetic'};
    expect(await preferences.setPinned(false), isFalse);
    expect(preferences.ready, isFalse);
    response = {'pinned': false, 'showActivity': true, 'extra': 'synthetic'};
    await preferences.initialize();
    expect(preferences.ready, isFalse);
    expect(preferences.showActivity, isFalse);
  });

  for (final collision in [false, true]) {
    testWidgets('Pocket pin/rank and activity stay private (collision=$collision)', (tester) async {
      final original = LunaRustBridge.personaLibrary.value;
      final ordinary = original.cards.firstWhere((card) => card.isDefault);
      final reserved = collision
          ? const CharacterCardDto(
              id: PocketRole.id, name: '普通角色', remarkName: '小佩',
              description: 'ordinary', characterSetting: '', openingStatement: '',
              chatStyle: '', advancedPrompt: '', marks: '', avatarPath: '',
              isDefault: false, scene: '',
            )
          : PocketRole.registrationCard;
      LunaRustBridge.personaLibrary.value = PersonaLibraryDto(
        activeCardId: ordinary.id, cards: [ordinary, reserved],
      );
      addTearDown(() => LunaRustBridge.personaLibrary.value = original);
      final controller = _VisibleController();
      final owner = ValueNotifier<PerlicaPocketController?>(controller);
      final registration = ValueNotifier(collision ? PocketRoleRegistration.unavailable : PocketRoleRegistration.registered);
      final store = _MemoryStore();
      final preferences = PocketInboxPreferences(store: store);
      addTearDown(controller.dispose);
      addTearDown(owner.dispose);
      addTearDown(registration.dispose);
      addTearDown(preferences.dispose);
      await preferences.initialize();
      final at = DateTime(2018, 6, 8, 11).millisecondsSinceEpoch;
      controller.visible = [PocketTurn(id: 'synthetic', user: 'PRIVATE_USER_SENTINEL', assistant: 'PRIVATE_ASSISTANT_SENTINEL', at: at)];
      final access = PocketRoleAccess(
        controller: controller, currentOwner: owner, registration: registration,
        inboxPreferences: preferences,
        chatRoute: () => MaterialPageRoute<void>(builder: (_) => const SizedBox.shrink()),
      );
      final ordinaryPins = <String>[];
      await tester.pumpWidget(MaterialApp(
        theme: buildLunaTheme(),
        home: LunaChatListScreen(
          conversations: [LunaConversationSummary(
            id: 'ordinary_lookup', title: 'Synthetic', characterCardId: reserved.id,
            isPinned: !collision, hasUnread: !collision,
          )],
          conversationPreview: (id) {
            if (!collision) throw StateError('reserved Pocket ordinary query');
            return (message: null, lastAtMs: null);
          },
          draftPreviewFor: (id) {
            if (!collision && id == reserved.id) throw StateError('reserved Pocket draft');
            return null;
          },
          onOpenRole: (_) {}, onCreateRole: () {}, onTogglePinRole: ordinaryPins.add,
          onClearRoleChat: (_) async {}, onDeleteRole: (_) async {},
          onOpenPerlica: () {}, perlicaPocketMode: true, pocketAccess: access,
        ),
      ));
      await tester.pumpAndSettle();
      final privateRow = find.byKey(PerlicaInboxTile.tileKey);
      final ordinaryRow = find.byKey(LunaChatListScreen.roleTileKey(ordinary.id));
      expect(privateRow, findsOneWidget);
      expect(tester.getTopLeft(privateRow).dy, greaterThan(tester.getTopLeft(ordinaryRow).dy));
      expect(controller.reads, 0);
      expect(find.descendant(of: privateRow, matching: find.byType(Badge)), findsNothing);

      final ordinaryPinRow = collision
          ? find.byKey(LunaChatListScreen.roleTileKey(reserved.id)) : ordinaryRow;
      await tester.longPress(ordinaryPinRow);
      await tester.pumpAndSettle();
      await tester.tap(find.text('置顶聊天'));
      await tester.pumpAndSettle();
      expect(ordinaryPins, [collision ? reserved.id : ordinary.id]);
      expect(store.writes, isEmpty);
      expect(preferences.pinned, isFalse);

      await tester.longPress(privateRow);
      await tester.pumpAndSettle();
      await tester.tap(find.text('置顶聊天'));
      await tester.pumpAndSettle();
      expect(preferences.pinned, isTrue);
      expect(ordinaryPins, hasLength(1));
      expect(tester.getTopLeft(privateRow).dy, lessThan(tester.getTopLeft(ordinaryRow).dy));
      expect(controller.reads, 0);
      expect(find.text('2018/6/8'), findsNothing);

      await preferences.setShowActivity(true);
      await tester.pumpAndSettle();
      expect(controller.reads, 0);
      controller.permitsHistory = true;
      controller.refresh();
      await tester.pumpAndSettle();
      expect(find.text('2018/6/8'), findsOneWidget);
      expect(find.textContaining('PRIVATE_', findRichText: true), findsNothing);

      await tester.longPress(privateRow);
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消置顶'));
      await tester.pumpAndSettle();
      expect(preferences.pinned, isFalse);
      // Authorized recency alone brings the Pocket row ahead of empty chats.
      expect(tester.getTopLeft(privateRow).dy, lessThan(tester.getTopLeft(ordinaryRow).dy));
      controller.permitsHistory = false;
      controller.refresh();
      await tester.pumpAndSettle();
      expect(find.text('2018/6/8'), findsNothing);
      expect(tester.getTopLeft(privateRow).dy, greaterThan(tester.getTopLeft(ordinaryRow).dy));
      controller.permitsHistory = true;
      controller.refresh();

      // Withdrawing the last visible turn must remove the timestamp, and an
      // owner replacement must also remove the old owner's pin/display.
      controller.visible = [];
      controller.refresh();
      await tester.pumpAndSettle();
      expect(find.text('2018/6/8'), findsNothing);
      await preferences.setPinned(true);
      await tester.pumpAndSettle();
      owner.value = null;
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(privateRow).dy, greaterThan(tester.getTopLeft(ordinaryRow).dy));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
