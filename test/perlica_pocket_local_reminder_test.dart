import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodCall, MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_local_reminder.dart';
import 'package:luna/perlica/pocket_local_reminder_screen.dart';
import 'package:luna/widgets/luna_surface.dart';

const _channel = MethodChannel('com.luna.luna/perlica_local_reminder');
const _reminder = PocketLocalReminder();
const _id = 'c25f74e7-e429-47c7-8a82-79de22234ebf';
const _exampleMs = 1797043200000;

Map<String, Object?> _response({
  String state = 'disabled',
  int dueAtMs = _exampleMs,
  String template = 'water',
  bool notify = false,
  bool notificationAvailable = false,
  String? reason,
  Object? item,
  int? nextAllowedAtMs,
}) => {
  'schemaVersion': 1,
  'state': state,
  'dueAtMs': state == 'disabled' ? null : dueAtMs,
  'template': state == 'disabled' ? null : template,
  'notify': notify,
  'item': item,
  'reason': reason,
  'notificationAvailable': notificationAvailable,
  'nextAllowedAtMs': nextAllowedAtMs,
};

Map<String, Object?> _item({
  String id = _id,
  String text = '如果方便，喝口水吧。',
  String source = 'local_reminder',
}) => {
  'id': id,
  'template': 'water',
  'text': text,
  'source': source,
  'deliveredAtMs': _exampleMs + 5000,
};

Matcher _failure(PocketLocalReminderFailure expected) =>
    isA<PocketLocalReminderException>().having((error) => error.failure, 'failure', expected);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  void mock(Future<Object?> Function(MethodCall) handler) {
    messenger.setMockMethodCallHandler(_channel, handler);
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  }

  Future<void> mount(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute<void>(
                  builder: (_) => const PocketLocalReminderScreen(),
                ),
              ),
              child: const Text('打开本机提醒设置'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开本机提醒设置'));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    if (target.evaluate().isEmpty) {
      final scroll = find.descendant(
        of: find.byKey(PocketLocalReminderScreen.screenKey),
        matching: find.byType(Scrollable),
      ).first;
      await tester.scrollUntilVisible(target, 150, scrollable: scroll);
    }
    await Scrollable.ensureVisible(tester.element(target), alignment: .4);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> tapKey(WidgetTester tester, Key key) => tap(tester, find.byKey(key));

  testWidgets('default is off; cancelling the actual settings dialog never arms', (tester) async {
    final calls = <String>[];
    mock((call) async {
      calls.add(call.method);
      expect(call.method, 'status');
      expect(call.arguments, isNull);
      return _response();
    });

    await mount(tester);
    expect(find.text('已关闭 · 没有提醒计划'), findsOneWidget);
    final switchControl = find.byKey(PocketLocalReminderScreen.notifyKey);
    expect(tester.widget<LunaPrismSwitch>(switchControl).value, isFalse);

    await tapKey(tester, PocketLocalReminderScreen.armKey);
    expect(find.text('安排一次本机提醒？'), findsOneWidget);
    expect(find.text('不发系统通知。'), findsOneWidget);
    expect(calls, ['status']);
    await tap(tester, find.text('取消'));
    expect(find.text('安排一次本机提醒？'), findsNothing);
    expect(calls.where((call) => call == 'arm'), isEmpty);

    await tapKey(tester, PocketLocalReminderScreen.backKey);
    expect(find.byKey(PocketLocalReminderScreen.screenKey), findsNothing);
    expect(find.text('打开本机提醒设置'), findsOneWidget);
    expect(calls, ['status']);
  });

  testWidgets('confirmation sends exact wire, shows due time, and can disable', (tester) async {
    final calls = <String>[];
    final due = clock.now().add(const Duration(hours: 8)).millisecondsSinceEpoch;
    var armed = false;
    mock((call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'status':
          expect(call.arguments, isNull);
        case 'arm':
          expect(call.arguments, {
            'delayHours': 8,
            'template': 'water',
            'notify': true,
            'consent': true,
          });
          armed = true;
        case 'disable':
          expect(call.arguments, isNull);
          armed = false;
        default:
          fail('unexpected ${call.method}');
      }
      return armed ? _response(state: 'armed', dueAtMs: due, notify: true) : _response();
    });
    await mount(tester);
    await tap(tester, find.text('8 小时'));
    await tap(tester, find.text('喝水'));
    await tapKey(tester, PocketLocalReminderScreen.notifyKey);
    await tapKey(tester, PocketLocalReminderScreen.armKey);
    expect(calls, ['status']);
    expect(find.textContaining('8 小时后（预计）'), findsOneWidget);
    await tapKey(tester, PocketLocalReminderScreen.confirmKey);
    expect(calls, ['status', 'arm']);
    expect(find.text('已安排 · 未到期'), findsOneWidget);
    final dueLabel = tester.widget<Text>(find.byKey(PocketLocalReminderScreen.dueKey));
    expect(dueLabel.data, startsWith('预计触发：'));
    expect(dueLabel.data, contains('本机时间'));
    expect(find.textContaining('当前不具备通知权限'), findsOneWidget);
    expect(find.textContaining('模型主动'), findsNothing);

    await tapKey(tester, PocketLocalReminderScreen.disableKey);
    expect(calls, ['status', 'arm', 'disable']);
    expect(find.text('已关闭 · 没有提醒计划'), findsOneWidget);
    expect(find.byKey(PocketLocalReminderScreen.dueKey), findsNothing);
  });

  testWidgets('system back cancels confirmation and lifecycle change invalidates it', (tester) async {
    final calls = <String>[];
    mock((call) async {
      calls.add(call.method);
      expect(call.method, 'status');
      return _response();
    });
    await mount(tester);
    await tapKey(tester, PocketLocalReminderScreen.armKey);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(PocketLocalReminderScreen.confirmKey), findsNothing);
    expect(find.byKey(PocketLocalReminderScreen.screenKey), findsOneWidget);

    await tapKey(tester, PocketLocalReminderScreen.armKey);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    await tapKey(tester, PocketLocalReminderScreen.confirmKey);
    expect(find.byKey(PocketLocalReminderScreen.confirmKey), findsNothing);
    expect(calls.where((call) => call == 'arm'), isEmpty);
  });

  testWidgets('unconfirmed due time is not delivery; refresh can report expiry', (tester) async {
    var reads = 0;
    final due = clock.now().subtract(const Duration(minutes: 5)).millisecondsSinceEpoch;
    mock((call) async {
      expect(call.method, 'status');
      expect(call.arguments, isNull);
      if (++reads == 1) return _response(state: 'armed', dueAtMs: due);
      return _response(state: 'missed', dueAtMs: due, reason: 'expired');
    });
    await mount(tester);
    expect(find.text('已到预计时间 · 尚未确认触发'), findsOneWidget);
    expect(find.textContaining('已触发'), findsNothing);
    await tapKey(tester, PocketLocalReminderScreen.refreshKey);
    expect(find.text('已过期 · 未触发，不会补发'), findsOneWidget);
    expect(find.byKey(PocketLocalReminderScreen.disableKey), findsNothing);
    expect(reads, 2);
  });

  testWidgets('delivered state can explicitly dismiss only its own stable ID', (tester) async {
    final calls = <String>[];
    mock((call) async {
      calls.add(call.method);
      if (call.method == 'status') {
        expect(call.arguments, isNull);
        return _response(state: 'delivered', item: _item());
      }
      expect(call.method, 'dismiss');
      expect(call.arguments, {'id': _id});
      return _response(state: 'dismissed');
    });
    await mount(tester);
    expect(find.text('已触发 · 仅保存在本机'), findsOneWidget);
    expect(find.text('本机模板：“如果方便，喝口水吧。”'), findsOneWidget);
    expect(calls, ['status']);
    await tapKey(tester, PocketLocalReminderScreen.dismissKey);
    expect(find.text('已移除本次提醒 · 不会重复'), findsOneWidget);
    expect(find.byKey(PocketLocalReminderScreen.dismissKey), findsNothing);
    expect(calls, ['status', 'dismiss']);
  });

  testWidgets('unclear write waits for manual status reconciliation, without retry', (tester) async {
    final writes = <String>[];
    mock((call) async {
      if (call.method == 'status') return _response();
      writes.add(call.method);
      expect(call.method, 'arm');
      expect(call.arguments, {
        'delayHours': 4,
        'template': 'check_in',
        'notify': false,
        'consent': true,
      });
      throw PlatformException(code: 'storage_error', message: 'hidden synthetic detail');
    });
    await mount(tester);
    await tapKey(tester, PocketLocalReminderScreen.armKey);
    await tapKey(tester, PocketLocalReminderScreen.confirmKey);
    expect(find.text('操作结果未确认。请先刷新状态，不会自动重试。'), findsOneWidget);
    expect(find.textContaining('synthetic detail'), findsNothing);
    expect(find.byKey(PocketLocalReminderScreen.armKey), findsNothing);
    await tapKey(tester, PocketLocalReminderScreen.refreshKey);
    expect(find.text('已关闭 · 没有提醒计划'), findsOneWidget);
    expect(writes, ['arm']);
  });

  test('projection is stable, read-only, and checks source, template and ID', () async {
    final calls = <String>[];
    var delivered = _item();
    mock((call) async {
      calls.add(call.method);
      expect(call.method, 'status');
      expect(call.arguments, isNull);
      return _response(state: 'delivered', item: delivered);
    });
    final projection = (
      id: _id,
      text: '如果方便，喝口水吧。',
      triggeredAt: DateTime.fromMillisecondsSinceEpoch(_exampleMs + 5000, isUtc: true),
    );
    expect(await _reminder.projection(), projection);
    expect(await _reminder.projection(), projection);

    for (final invalid in [
      _item(source: 'model_reply'),
      _item(text: '合成的自由文本'),
      _item(id: 'synthetic-not-a-uuid'),
      {..._item(), 'deliveredAtMs': _exampleMs - 1},
      {..._item(), 'internalHistory': 'synthetic'},
    ]) {
      delivered = invalid;
      await expectLater(
        _reminder.projection(),
        throwsA(_failure(PocketLocalReminderFailure.unconfirmed)),
      );
    }
    expect(calls, everyElement('status'));
  });

  test('arm without explicit consent or supported delay never crosses the channel', () async {
    mock((call) async => fail('unexpected ${call.method}'));
    for (final (delay, consent) in [(4, false), (1, true)]) {
      await expectLater(
        _reminder.arm(
          delayHours: delay,
          template: PocketLocalReminderTemplate.rest,
          notify: false,
          consent: consent,
        ),
        throwsA(_failure(PocketLocalReminderFailure.invalidArguments)),
      );
    }
  });
}
