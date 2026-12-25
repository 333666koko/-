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
const _starting = (revision: 'synthetic-revision', version: 17);
const _password = '合成🪐口令ABCD';

class _Controller extends PerlicaPocketController {
  PocketBackupVersion? version = _starting;

  @override
  PocketBackupVersion? get backupArchiveVersion => version;

  void update(PocketBackupVersion? value) {
    version = value;
    notifyListeners();
  }

  @override
  Future<void> clearHistory() async => fail('must not change local history');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  void mock(Future<Object?> Function(MethodCall) handler) {
    messenger.setMockMethodCallHandler(_channel, handler);
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  }

  Future<_Controller> mount(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final controller = _Controller();
    await tester.pumpWidget(MaterialApp(home: PocketSettings(controller: controller)));
    addTearDown(controller.dispose);
    return controller;
  }

  Future<void> tap(WidgetTester tester, Key key) async {
    final target = find.byKey(key);
    if (target.evaluate().isEmpty) {
      final outer = find.descendant(
        of: find.byKey(PocketSettings.screenKey),
        matching: find.byType(Scrollable),
      ).first;
      await tester.scrollUntilVisible(target, 160, scrollable: outer);
    }
    await Scrollable.ensureVisible(tester.element(target), alignment: .4);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> choose(WidgetTester tester, {bool preview = false}) async {
    await tap(tester, preview ? PocketSettings.previewArchiveKey : PocketSettings.exportArchiveKey);
    expect(find.byKey(PocketSettings.archivePasswordKey), findsNothing);
    await tap(tester, PocketSettings.chooseArchiveKey);
  }

  Future<void> enter(WidgetTester tester, String password) async {
    await tester.enterText(find.byKey(PocketSettings.archivePasswordKey), password);
    await tester.pumpAndSettle();
  }

  test('validates Unicode scalars and UTF-8 bytes without normalization', () {
    expect(validPocketBackupPassword('abcdefg'), isFalse);
    expect(validPocketBackupPassword(' 🪐abcdef'), isTrue);
    expect(validPocketBackupPassword(List.filled(7, '🪐').join()), isFalse);
    expect(validPocketBackupPassword(List.filled(8, '🪐').join()), isTrue);
    expect(validPocketBackupPassword(List.filled(256, '🪐').join()), isTrue);
    expect(validPocketBackupPassword(List.filled(256, '🪐').join() + 'x'), isFalse);
    expect(validPocketBackupPassword('synthetic${String.fromCharCode(0xd800)}'), isFalse);
    expect(validPocketBackupPassword('synthetic${String.fromCharCode(0xdc00)}'), isFalse);
  });

  test('wipes Dart password bytes after acknowledgement or failure', () async {
    mock((call) async {
      final args = call.arguments as Map<Object?, Object?>;
      expect(args['password'], isA<Uint8List>());
      expect(args['consent'], isTrue);
      if (call.method == 'preview') throw PlatformException(code: 'POCKET_BACKUP_FAILED');
      return {'ok': true};
    });
    final bytes = PocketBackup.encodePassword(_password);
    await const PocketBackup().export(_starting, bytes);
    expect(bytes, everyElement(0));
    final failedBytes = PocketBackup.encodePassword(_password);
    await expectLater(const PocketBackup().preview(failedBytes), throwsA(isA<PocketBackupException>()));
    expect(failedBytes, everyElement(0));
  });

  testWidgets('uses exact export wire only after resumed and newly confirmed', (tester) async {
    final calls = <String>[];
    final picker = Completer<Map<String, bool>>();
    final completion = Completer<Map<String, bool>>();
    mock((call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'chooseExport':
          expect(call.arguments, isEmpty);
          return picker.future;
        case 'export':
          expect(call.arguments, {
            'revision': _starting.revision,
            'version': _starting.version,
            'password': PocketBackup.encodePassword(_password),
            'consent': true,
          });
          return completion.future;
        case 'discard':
          expect(call.arguments, isEmpty);
          return null;
        default:
          return fail('unexpected ${call.method}');
      }
    });
    final controller = await mount(tester);
    await choose(tester);
    expect(calls, ['chooseExport']);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    controller.update(null);
    picker.complete({'selected': true});
    await tester.pump();
    expect(find.byKey(PocketSettings.archivePasswordKey), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.byKey(PocketSettings.archivePasswordKey), findsNothing);
    controller.update(_starting);
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byKey(PocketSettings.archivePasswordKey));
    expect(field.obscureText, isTrue);
    await enter(tester, 'abcdefg');
    expect(calls, ['chooseExport']);
    await enter(tester, _password);
    final passwordController = field.controller!;
    await tester.tap(find.byKey(PocketSettings.confirmArchiveKey));
    expect(passwordController.text, isEmpty);
    await tester.pumpAndSettle();
    expect(calls, ['chooseExport', 'export']);
    completion.complete({'ok': true});
    await tester.pumpAndSettle();
    expect(calls, ['chooseExport', 'export', 'discard']);
    expect(find.textContaining('加密档案已导出'), findsOneWidget);
  });

  testWidgets('null or stale read-only archive version disables export/restore rather than guessing empty', (tester) async {
    mock((call) async => fail('disabled archive controls must not cross the channel: ${call.method}'));
    final controller = await mount(tester);
    controller.update(null);
    await tester.pumpAndSettle();
    final exportRow = find.byWidgetPredicate(
      (widget) => widget is LunaSettingsRow && widget.rowKey == PocketSettings.exportArchiveKey,
    );
    final restoreRow = find.byWidgetPredicate(
      (widget) => widget is LunaSettingsRow && widget.rowKey == PocketSettings.restoreArchiveKey,
    );
    await tap(tester, PocketSettings.exportArchiveKey);
    expect(tester.widget<LunaSettingsRow>(exportRow).onTap, isNull);
    expect(tester.widget<LunaSettingsRow>(restoreRow).onTap, isNull);
  });

  testWidgets('rejects changed version after picker without requesting password', (tester) async {
    final calls = <String>[];
    final picker = Completer<Map<String, bool>>();
    mock((call) async {
      calls.add(call.method);
      return call.method == 'chooseExport' ? picker.future : null;
    });
    final controller = await mount(tester);
    await choose(tester);
    controller.update((revision: _starting.revision, version: 18));
    picker.complete({'selected': true});
    await tester.pumpAndSettle();
    expect(calls, ['chooseExport', 'discard']);
    expect(find.byKey(PocketSettings.archivePasswordKey), findsNothing);
    expect(find.textContaining('未导出'), findsOneWidget);
  });

  testWidgets('background during password confirmation clears and discards', (tester) async {
    final calls = <String>[];
    mock((call) async {
      calls.add(call.method);
      return call.method == 'chooseExport' ? {'selected': true} : null;
    });
    await mount(tester);
    await choose(tester);
    await enter(tester, _password);
    final field = tester.widget<TextField>(find.byKey(PocketSettings.archivePasswordKey));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(field.controller!.text, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(calls, ['chooseExport', 'discard']);
    expect(find.byKey(PocketSettings.archivePasswordKey), findsNothing);
  });

  testWidgets('picker cancellation never opens an editor or executes', (tester) async {
    final calls = <String>[];
    mock((call) async {
      calls.add(call.method);
      return call.method == 'chooseExport' ? {'selected': false} : null;
    });
    await mount(tester);
    await choose(tester);
    expect(calls, ['chooseExport', 'discard']);
    expect(find.byKey(PocketSettings.archivePasswordKey), findsNothing);
    expect(find.byKey(PocketSettings.archiveStatusKey), findsNothing);
  });

  testWidgets('switching configured revision during confirmation invalidates', (tester) async {
    final calls = <String>[];
    mock((call) async {
      calls.add(call.method);
      return call.method == 'chooseExport' ? {'selected': true} : null;
    });
    final controller = await mount(tester);
    await choose(tester);
    await enter(tester, _password);
    final field = tester.widget<TextField>(find.byKey(PocketSettings.archivePasswordKey));
    controller.update((revision: 'new-synthetic-revision', version: _starting.version));
    expect(field.controller!.text, isEmpty);
    await tester.pumpAndSettle();
    expect(calls, ['chooseExport', 'discard']);
    expect(find.byKey(PocketSettings.archivePasswordKey), findsNothing);
    expect(find.textContaining('版本或授权已变化'), findsOneWidget);
  });

  testWidgets('read-only preview needs no API and shows summary only', (tester) async {
    final calls = <String>[];
    mock((call) async {
      calls.add(call.method);
      if (call.method == 'choosePreview') {
        expect(call.arguments, isEmpty);
        return {'selected': true};
      }
      if (call.method == 'preview') {
        expect(call.arguments, {
          'consent': true,
          'password': PocketBackup.encodePassword(_password),
        });
        return {'ok': true, 'schema': 1, 'turns': 2, 'stickers': 3, 'voices': 4};
      }
      return null;
    });
    final controller = await mount(tester);
    controller.update(null);
    await choose(tester, preview: true);
    await enter(tester, _password);
    await tap(tester, PocketSettings.confirmArchiveKey);
    expect(calls, ['choosePreview', 'preview', 'discard']);
    expect(find.textContaining('对话 2 条 · 表情 3 个 · 音频 4 条'), findsOneWidget);
  });

  testWidgets('uncertain write asks for verification and never retries', (tester) async {
    final calls = <String>[];
    mock((call) async {
      calls.add(call.method);
      if (call.method == 'chooseExport') return {'selected': true};
      if (call.method == 'export') {
        throw PlatformException(code: 'POCKET_BACKUP_UNCONFIRMED');
      }
      return null;
    });
    await mount(tester);
    await choose(tester);
    await enter(tester, _password);
    await tap(tester, PocketSettings.confirmArchiveKey);
    expect(calls, ['chooseExport', 'export', 'discard']);
    expect(find.textContaining('写入状态未确认'), findsOneWidget);
    expect(find.textContaining('加密档案已导出'), findsNothing);
  });
}
