import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodCall, MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_backup.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_settings.dart';
import 'package:luna/widgets/luna_cute_controls.dart' show LunaSettingsRow;

const _channel = MethodChannel('com.luna.luna/perlica_pocket_backup');
const _initial = (revision: 'synthetic-before', version: 17);
const _updated = (revision: 'synthetic-after', version: 18);
const _token = 'b435e8ee-a937-4cda-bd72-d9f247fe94d4';
const _first = '合成🪐口令ABCD';
const _second = 'synthetic-second';
const _summary = {
  'ok': true, 'schema': 2, 'turns': 5, 'stickers': 3, 'voices': 1, 'token': _token,
};
const _receipt = {'ok': true, 'revision': 'synthetic-after', 'version': 18};

class _Controller extends PerlicaPocketController {
  _Controller(this.calls);

  final List<String> calls;
  PocketBackupVersion? snapshot = _initial;
  bool hasConfiguration = true;
  bool savesHistory = true;
  int count = 0;
  Completer<bool>? reading;

  @override
  bool get configured => hasConfiguration;

  @override
  bool get historyEnabled => savesHistory;

  @override
  PocketBackupVersion? get restoreArchiveVersion => snapshot;

  @override
  int get savedTurnCount => count;

  void update(PocketBackupVersion? value) {
    snapshot = value;
    notifyListeners();
  }

  @override
  Future<bool> reloadAfterRestore({required String revision, required int version}) async {
    expect((revision: revision, version: version), _updated);
    calls.add('reload');
    final pending = reading;
    final confirmed = pending == null || await pending.future;
    if (confirmed) {
      count = 5;
      update(null);
    }
    return confirmed;
  }

  @override
  Future<void> refreshAfterUnconfirmedRestore() async {
    calls.add('refresh');
    // Even a newly visible archive cannot turn a missing ACK into success.
    count = 5;
    update(null);
  }

  @override
  Future<void> clearHistory() async => fail('must not clear the local archive');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  void mock(Future<Object?> Function(MethodCall) handler) {
    messenger.setMockMethodCallHandler(_channel, handler);
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  }

  void mockRestore(
    List<String> calls, {
    Future<Object?> Function()? choose,
    Future<Object?> Function()? prepare,
    Future<Object?> Function()? commit,
  }) {
    mock((call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'chooseRestore':
          expect(call.arguments, isEmpty);
          return choose == null ? {'selected': true} : choose();
        case 'prepareRestore':
          expect((call.arguments as Map)['password'], isA<Uint8List>());
          expect(call.arguments, {
            'revision': _initial.revision,
            'version': _initial.version,
            'password': PocketBackup.encodePassword(_first),
            'consent': true,
          });
          return prepare == null ? _summary : prepare();
        case 'commitRestore':
          expect((call.arguments as Map)['password'], isA<Uint8List>());
          expect(call.arguments, {
            'token': _token,
            'revision': _initial.revision,
            'version': _initial.version,
            'password': PocketBackup.encodePassword(_second),
            'consent': true,
          });
          return commit == null ? _receipt : commit();
        case 'discard':
          expect(call.arguments, isEmpty);
          return null;
        default:
          return fail('unexpected ${call.method}');
      }
    });
  }

  Future<void> mount(WidgetTester tester, _Controller controller) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(MaterialApp(home: PocketSettings(controller: controller)));
  }

  _Controller controllerFor(List<String> calls) {
    final controller = _Controller(calls);
    addTearDown(controller.dispose);
    return controller;
  }

  Future<void> reveal(WidgetTester tester, Finder target) async {
    if (target.evaluate().isEmpty) {
      final outer = find.descendant(
        of: find.byKey(PocketSettings.screenKey), matching: find.byType(Scrollable),
      ).first;
      await tester.scrollUntilVisible(target, 160, scrollable: outer);
    }
    await Scrollable.ensureVisible(tester.element(target), alignment: .4);
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Key key) async {
    final target = find.byKey(key);
    await reveal(tester, target);
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> select(WidgetTester tester) async {
    await tap(tester, PocketSettings.restoreArchiveKey);
    expect(find.byKey(PocketSettings.archivePasswordKey), findsNothing);
    await tap(tester, PocketSettings.chooseArchiveKey);
  }

  Future<void> prepare(WidgetTester tester) async {
    await tester.enterText(find.byKey(PocketSettings.archivePasswordKey), _first);
    await tap(tester, PocketSettings.confirmArchiveKey);
  }

  Future<void> commit(WidgetTester tester) async {
    await tester.enterText(find.byKey(PocketSettings.restorePasswordKey), _second);
    await tap(tester, PocketSettings.confirmRestoreKey);
  }

  testWidgets('requires saved configuration, history and an empty native snapshot', (tester) async {
    final calls = <String>[];
    mockRestore(calls);
    final controller = controllerFor(calls)..hasConfiguration = false;
    await mount(tester, controller);
    final row = find.byWidgetPredicate(
      (widget) => widget is LunaSettingsRow && widget.rowKey == PocketSettings.restoreArchiveKey,
    );
    await reveal(tester, find.byKey(PocketSettings.restoreArchiveKey));
    expect(tester.widget<LunaSettingsRow>(row).onTap, isNull);
    controller
      ..hasConfiguration = true
      ..savesHistory = false
      ..update(_initial);
    await tester.pumpAndSettle();
    expect(tester.widget<LunaSettingsRow>(row).onTap, isNull);
    controller
      ..savesHistory = true
      ..count = 2
      ..update(null);
    await tester.pumpAndSettle();
    expect(tester.widget<LunaSettingsRow>(row).onTap, isNull);
    expect(calls, isEmpty);
  });

  testWidgets('a cancelled restore review leaves the live archive untouched', (tester) async {
    final calls = <String>[];
    mockRestore(calls, choose: () async => {'selected': false});
    final controller = controllerFor(calls)
      ..count = 3
      ..snapshot = (revision: 'live-before', version: 29);
    await mount(tester, controller);
    await reveal(tester, find.byKey(PocketSettings.restoreArchiveKey));
    final row = find.byWidgetPredicate(
      (widget) => widget is LunaSettingsRow && widget.rowKey == PocketSettings.restoreArchiveKey,
    );
    expect(tester.widget<LunaSettingsRow>(row).onTap, isNull,
        reason: 'restore must not be offered for a non-empty native Pocket archive');
    expect(calls, isEmpty);
    expect(controller.savedTurnCount, 3);
  });

  testWidgets('stale empty pointer is not treated as an empty backup restore target', (tester) async {
    final calls = <String>[];
    mockRestore(calls);
    final controller = controllerFor(calls)
      ..count = 0
      ..snapshot = null;
    await mount(tester, controller);
    final row = find.byWidgetPredicate(
      (widget) => widget is LunaSettingsRow && widget.rowKey == PocketSettings.restoreArchiveKey,
    );
    await reveal(tester, find.byKey(PocketSettings.restoreArchiveKey));
    expect(tester.widget<LunaSettingsRow>(row).onTap, isNull,
        reason: 'unknown native pointer version disables restore instead of assuming empty');
    expect(controller.savedTurnCount, 0);
    expect(calls, isEmpty);
  });

  testWidgets('picker cancellation never obtains a password or submits', (tester) async {
    final calls = <String>[];
    mockRestore(calls, choose: () async => {'selected': false});
    await mount(tester, controllerFor(calls));
    await select(tester);
    expect(calls, ['chooseRestore', 'discard']);
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('picker waits for a matching resumed snapshot and rejects a changed one', (tester) async {
    final calls = <String>[];
    final picker = Completer<Map<String, bool>>();
    mockRestore(calls, choose: () => picker.future);
    final controller = controllerFor(calls);
    await mount(tester, controller);
    await select(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    controller.update(null);
    picker.complete({'selected': true});
    await tester.pump();
    expect(find.byKey(PocketSettings.archivePasswordKey), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.byKey(PocketSettings.archivePasswordKey), findsNothing);
    controller.update((revision: 'different-config', version: _initial.version));
    await tester.pumpAndSettle();
    expect(calls, ['chooseRestore', 'discard']);
    expect(find.byKey(PocketSettings.archivePasswordKey), findsNothing);
    expect(find.textContaining('未提交恢复'), findsOneWidget);
  });

  testWidgets('picker can resume after rereading the same snapshot', (tester) async {
    final calls = <String>[];
    final picker = Completer<Map<String, bool>>();
    mockRestore(calls, choose: () => picker.future);
    final controller = controllerFor(calls);
    await mount(tester, controller);
    await select(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    controller.update(null);
    picker.complete({'selected': true});
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.byKey(PocketSettings.archivePasswordKey), findsNothing);
    controller.update(_initial);
    await tester.pumpAndSettle();
    expect(find.byKey(PocketSettings.archivePasswordKey), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(calls, ['chooseRestore', 'discard']);
  });

  testWidgets('native strict refusal never exposes a second confirmation', (tester) async {
    final calls = <String>[];
    mockRestore(calls, prepare: () async {
      throw PlatformException(code: 'POCKET_BACKUP_FAILED');
    });
    await mount(tester, controllerFor(calls));
    await select(tester);
    await prepare(tester);
    expect(calls, ['chooseRestore', 'prepareRestore', 'discard']);
    expect(find.byKey(PocketSettings.restorePasswordKey), findsNothing);
    expect(find.textContaining('未提交恢复'), findsOneWidget);
  });

  testWidgets('fresh password and explicit summary confirmation precede verified success', (tester) async {
    final calls = <String>[];
    mockRestore(calls);
    final read = Completer<bool>();
    final controller = controllerFor(calls)..reading = read;
    await mount(tester, controller);
    await select(tester);
    final firstField = tester.widget<TextField>(find.byKey(PocketSettings.archivePasswordKey));
    expect(firstField.obscureText, isTrue);
    await tester.enterText(find.byKey(PocketSettings.archivePasswordKey), _first);
    await tester.pump();
    await tester.tap(find.byKey(PocketSettings.confirmArchiveKey));
    expect(firstField.controller!.text, isEmpty);
    await tester.pumpAndSettle();
    expect(calls, ['chooseRestore', 'prepareRestore']);
    expect(find.textContaining('对话 5 条 · 表情 3 个 · 音频 1 条'), findsOneWidget);
    final secondField = tester.widget<TextField>(find.byKey(PocketSettings.restorePasswordKey));
    expect(secondField.obscureText, isTrue);
    expect(secondField.controller!.text, isEmpty);
    expect(identical(secondField.controller, firstField.controller), isFalse);
    await tester.enterText(find.byKey(PocketSettings.restorePasswordKey), _second);
    await tester.pump();
    expect(calls, ['chooseRestore', 'prepareRestore']);
    await tester.tap(find.byKey(PocketSettings.confirmRestoreKey));
    expect(secondField.controller!.text, isEmpty);
    await tester.pumpAndSettle();
    expect(calls, ['chooseRestore', 'prepareRestore', 'commitRestore', 'reload']);
    expect(find.textContaining('已恢复到本机'), findsNothing);
    read.complete(true);
    await tester.pumpAndSettle();
    expect(calls, ['chooseRestore', 'prepareRestore', 'commitRestore', 'reload', 'discard']);
    expect(find.textContaining('已恢复到本机'), findsOneWidget);
    final count = find.textContaining('本机已保存对话：5 条');
    if (count.evaluate().isEmpty) {
      final outer = find.descendant(
        of: find.byKey(PocketSettings.screenKey), matching: find.byType(Scrollable),
      ).first;
      await tester.scrollUntilVisible(count, -160, scrollable: outer);
    }
    expect(count, findsOneWidget);
  });

  testWidgets('canceling the summary discards its token without a write', (tester) async {
    final calls = <String>[];
    mockRestore(calls);
    await mount(tester, controllerFor(calls));
    await select(tester);
    await prepare(tester);
    await tester.enterText(find.byKey(PocketSettings.restorePasswordKey), _second);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(calls, ['chooseRestore', 'prepareRestore', 'discard']);
    expect(find.byKey(PocketSettings.restorePasswordKey), findsNothing);
  });

  testWidgets('a configuration switch after prepare clears the second editor', (tester) async {
    final calls = <String>[];
    mockRestore(calls);
    final controller = controllerFor(calls);
    await mount(tester, controller);
    await select(tester);
    await prepare(tester);
    await tester.enterText(find.byKey(PocketSettings.restorePasswordKey), _second);
    final field = tester.widget<TextField>(find.byKey(PocketSettings.restorePasswordKey));
    controller.update((revision: 'fresh-config', version: _initial.version));
    expect(field.controller!.text, isEmpty);
    await tester.pumpAndSettle();
    expect(calls, ['chooseRestore', 'prepareRestore', 'discard']);
    expect(find.byKey(PocketSettings.restorePasswordKey), findsNothing);
  });

  testWidgets('replacing the controller invalidates even the same revision and version', (tester) async {
    final calls = <String>[];
    mockRestore(calls);
    await mount(tester, controllerFor(calls));
    await select(tester);
    await prepare(tester);
    await tester.enterText(find.byKey(PocketSettings.restorePasswordKey), _second);
    await mount(tester, controllerFor(calls));
    await tester.pumpAndSettle();
    expect(calls, ['chooseRestore', 'prepareRestore', 'discard']);
    expect(find.byKey(PocketSettings.restorePasswordKey), findsNothing);
  });

  testWidgets('covering the summary with a different route discards it', (tester) async {
    final calls = <String>[];
    mockRestore(calls);
    await mount(tester, controllerFor(calls));
    await select(tester);
    await prepare(tester);
    final navigator = Navigator.of(tester.element(find.byKey(PocketSettings.restorePasswordKey)));
    unawaited(navigator.push<void>(MaterialPageRoute(
      builder: (_) => const Scaffold(body: Text('synthetic-cover')),
    )));
    await tester.pumpAndSettle();
    expect(calls, ['chooseRestore', 'prepareRestore', 'discard']);
    expect(find.text('synthetic-cover'), findsOneWidget);
    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.byKey(PocketSettings.restorePasswordKey), findsNothing);
  });

  testWidgets('background between prepare and commit discards the draft', (tester) async {
    final calls = <String>[];
    mockRestore(calls);
    await mount(tester, controllerFor(calls));
    await select(tester);
    await prepare(tester);
    await tester.enterText(find.byKey(PocketSettings.restorePasswordKey), _second);
    final field = tester.widget<TextField>(find.byKey(PocketSettings.restorePasswordKey));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(field.controller!.text, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(calls, ['chooseRestore', 'prepareRestore', 'discard']);
    expect(find.byKey(PocketSettings.restorePasswordKey), findsNothing);
  });

  testWidgets('an expired draft closes without submitting', (tester) async {
    final calls = <String>[];
    mockRestore(calls);
    await mount(tester, controllerFor(calls));
    await select(tester);
    await prepare(tester);
    await tester.pump(PocketBackup.restoreTokenLifetime);
    await tester.pumpAndSettle();
    expect(calls, ['chooseRestore', 'prepareRestore', 'discard']);
    expect(find.byKey(PocketSettings.restorePasswordKey), findsNothing);
    expect(find.textContaining('已过期'), findsOneWidget);
  });

  testWidgets('uncertain commit rereads without retry or promotion to success', (tester) async {
    final calls = <String>[];
    mockRestore(calls, commit: () async {
      throw PlatformException(code: 'POCKET_BACKUP_UNCONFIRMED');
    });
    await mount(tester, controllerFor(calls));
    await select(tester);
    await prepare(tester);
    await commit(tester);
    expect(calls, ['chooseRestore', 'prepareRestore', 'commitRestore', 'discard', 'refresh']);
    expect(find.textContaining('恢复结果待查'), findsOneWidget);
    expect(find.textContaining('已恢复到本机'), findsNothing);
  });

  testWidgets('missing commit receipt times out and any late ACK is ignored', (tester) async {
    final calls = <String>[];
    final unreturned = Completer<Map<String, Object>>();
    mockRestore(calls, commit: () => unreturned.future);
    await mount(tester, controllerFor(calls));
    await select(tester);
    await prepare(tester);
    await commit(tester);
    expect(calls, ['chooseRestore', 'prepareRestore', 'commitRestore']);
    await tester.pump(const Duration(seconds: 31));
    await tester.pumpAndSettle();
    expect(calls, ['chooseRestore', 'prepareRestore', 'commitRestore', 'discard', 'refresh']);
    unreturned.complete(_receipt);
    await tester.pumpAndSettle();
    expect(calls, ['chooseRestore', 'prepareRestore', 'commitRestore', 'discard', 'refresh']);
    expect(find.textContaining('恢复结果待查'), findsOneWidget);
    expect(find.textContaining('已恢复到本机'), findsNothing);
  });

  testWidgets('a successful commit receipt is not enough if reload cannot verify', (tester) async {
    final calls = <String>[];
    mockRestore(calls);
    final controller = controllerFor(calls)..reading = (Completer<bool>()..complete(false));
    await mount(tester, controller);
    await select(tester);
    await prepare(tester);
    await commit(tester);
    expect(calls, ['chooseRestore', 'prepareRestore', 'commitRestore', 'reload', 'discard']);
    expect(find.textContaining('恢复结果待查'), findsOneWidget);
    expect(find.textContaining('已恢复到本机'), findsNothing);
  });

  test('strict restore responses reject wrong fields and wipe input bytes', () async {
    mock((call) async {
      if (call.method == 'prepareRestore') return {..._summary, 'token': 1};
      return {..._receipt, 'version': _initial.version};
    });
    const backup = PocketBackup();
    final first = PocketBackup.encodePassword(_first);
    await expectLater(backup.prepareRestore(_initial, first), throwsA(isA<PocketBackupException>()));
    expect(first, everyElement(0));
    final second = PocketBackup.encodePassword(_second);
    await expectLater(
      backup.commitRestore(_initial, _token, second),
      throwsA(isA<PocketBackupException>().having((error) => error.unconfirmed, 'unconfirmed', isTrue)),
    );
    expect(second, everyElement(0));
  });
}
