import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/perlica_initiative.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.perlica.lunafull/calendar');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final epoch = DateTime(2026, 12, 21, 9);

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('default-off means no timer and no transport call', () async {
    var turns = 0;
    final controller = PerlicaInitiativeController(
      turn: (_, __) async {
        turns++;
        return '你好';
      },
    );
    expect(controller.state, PerlicaInitiativeState.idle);
    expect(turns, 0);
    controller.dispose();
  });

  test(
    'valid explicit arm waits once, uses fixed 接着 prompt, and displays source',
    () async {
      var now = epoch;
      void Function()? fire;
      var turns = 0;
      int? number;
      String? prompt;
      final controller = PerlicaInitiativeController(
        now: () => now,
        schedule: (_, callback) {
          fire = callback;
          return () {};
        },
        turn: (n, p) async {
          turns++;
          number = n;
          prompt = p;
          return '这是一条建议。';
        },
      );
      expect(
        controller.arm(
          number: 3,
          expiresAt: epoch.add(const Duration(seconds: 120)),
          connectionId: 'c1',
          mode: PerlicaInitiativeMode.organize,
          idleSeconds: 30,
          verified: true,
          connected: true,
          foreground: true,
          selected: true,
          busy: false,
          night: false,
        ),
        isTrue,
      );
      expect(controller.state, PerlicaInitiativeState.armed);
      expect(turns, 0);
      fire!();
      await Future<void>.delayed(Duration.zero);
      expect(turns, 1);
      expect(number, 3);
      expect(prompt, contains('反馈和当前方案'));
      expect(prompt, isNot(contains('拒绝')));
      expect(prompt, isNot(contains('「')));
      expect(prompt, isNot(contains('保存')));
      expect(controller.state, PerlicaInitiativeState.presented);
      expect(controller.presentation!.sourceHeader, '来源：接着 3（本次列表）');
      expect(controller.presentation!.saved, isFalse);
      controller.dispose();
    },
  );

  test('cancel before idle prevents delayed output and cannot rearm', () async {
    void Function()? fire;
    var turns = 0;
    final controller = PerlicaInitiativeController(
      now: () => epoch,
      schedule: (_, callback) {
        fire = callback;
        return () {};
      },
      turn: (_, __) async {
        turns++;
        return '不应发生';
      },
    );
    expect(
      controller.arm(
        number: 1,
        expiresAt: epoch.add(const Duration(seconds: 120)),
        connectionId: 'c',
        mode: PerlicaInitiativeMode.chat,
        idleSeconds: 15,
        verified: true,
        connected: true,
        foreground: true,
        selected: true,
        busy: false,
        night: false,
      ),
      isTrue,
    );
    controller.invalidate(PerlicaInitiativeStopReason.cancelled);
    fire!();
    await Future<void>.delayed(Duration.zero);
    expect(turns, 0);
    expect(
      controller.arm(
        number: 1,
        expiresAt: epoch.add(const Duration(seconds: 120)),
        connectionId: 'c',
        mode: PerlicaInitiativeMode.chat,
        idleSeconds: 15,
        verified: true,
        connected: true,
        foreground: true,
        selected: true,
        busy: false,
        night: false,
      ),
      isFalse,
    );
    controller.dispose();
  });

  test('expired list does not invoke model', () async {
    var now = epoch;
    void Function()? fire;
    var turns = 0;
    final controller = PerlicaInitiativeController(
      now: () => now,
      schedule: (_, callback) {
        fire = callback;
        return () {};
      },
      turn: (_, __) async {
        turns++;
        return 'late';
      },
    );
    controller.arm(
      number: 2,
      expiresAt: epoch.add(const Duration(seconds: 120)),
      connectionId: 'c',
      mode: PerlicaInitiativeMode.chat,
      idleSeconds: 15,
      verified: true,
      connected: true,
      foreground: true,
      selected: true,
      busy: false,
      night: false,
    );
    now = epoch.add(const Duration(seconds: 120));
    fire!();
    await Future<void>.delayed(Duration.zero);
    expect(turns, 0);
    expect(controller.state, PerlicaInitiativeState.stopped);
    expect(controller.stopReason, PerlicaInitiativeStopReason.expired);
    controller.dispose();
  });

  test(
    'foreground, busy, night, and unknown input gate arming or cancel it',
    () async {
      var turns = 0;
      void Function()? fire;
      final controller = PerlicaInitiativeController(
        now: () => epoch,
        schedule: (_, callback) {
          fire = callback;
          return () {};
        },
        turn: (_, __) async {
          turns++;
          return 'late';
        },
      );
      bool arm({
        bool foreground = true,
        bool busy = false,
        bool night = false,
      }) => controller.arm(
        number: 1,
        expiresAt: epoch.add(const Duration(seconds: 120)),
        connectionId: 'c',
        mode: PerlicaInitiativeMode.chat,
        idleSeconds: 15,
        verified: true,
        connected: true,
        foreground: foreground,
        selected: true,
        busy: busy,
        night: night,
      );
      expect(arm(foreground: false), isFalse);
      expect(arm(busy: true), isFalse);
      expect(arm(night: true), isFalse);
      expect(arm(), isTrue);
      controller.invalidate(PerlicaInitiativeStopReason.otherInput);
      fire!();
      await Future<void>.delayed(Duration.zero);
      expect(turns, 0);
      controller.dispose();
    },
  );

  test('silent response is not presented', () async {
    void Function()? fire;
    final controller = PerlicaInitiativeController(
      now: () => epoch,
      schedule: (_, callback) {
        fire = callback;
        return () {};
      },
      turn: (_, __) async => '暂不打扰',
    );
    controller.arm(
      number: 1,
      expiresAt: epoch.add(const Duration(seconds: 120)),
      connectionId: 'c',
      mode: PerlicaInitiativeMode.chat,
      idleSeconds: 15,
      verified: true,
      connected: true,
      foreground: true,
      selected: true,
      busy: false,
      night: false,
    );
    fire!();
    await Future<void>.delayed(Duration.zero);
    expect(controller.state, PerlicaInitiativeState.silent);
    expect(controller.presentation, isNull);
    controller.dispose();
  });

  test('turn rejection fails once without retry', () async {
    void Function()? fire;
    var turns = 0;
    final controller = PerlicaInitiativeController(
      now: () => epoch,
      schedule: (_, callback) {
        fire = callback;
        return () {};
      },
      turn: (_, __) async {
        turns++;
        throw const FormatException();
      },
    );
    controller.arm(
      number: 1,
      expiresAt: epoch.add(const Duration(seconds: 120)),
      connectionId: 'c',
      mode: PerlicaInitiativeMode.chat,
      idleSeconds: 15,
      verified: true,
      connected: true,
      foreground: true,
      selected: true,
      busy: false,
      night: false,
    );
    fire!();
    await Future<void>.delayed(Duration.zero);
    fire!();
    await Future<void>.delayed(Duration.zero);
    expect(turns, 1);
    expect(controller.state, PerlicaInitiativeState.failed);
    controller.dispose();
  });

  test(
    'all fixed prompts avoid gateway quote and selection refusal tokens',
    () {
      for (final mode in PerlicaInitiativeMode.values) {
        final prompt = PerlicaInitiativeController.promptFor(mode);
        expect(prompt, isNot(matches(RegExp(r'[「」『』“”‘’《》〈〉〝〞〟`"<>]'))));
        expect(
          prompt,
          isNot(
            matches(
              RegExp(
                r'拒绝|撤回|收回|停用|暂停|取消|不要|勿|无需|别(?:再|提|用|看|查|说|讲|把)|不再|不用|不想|更正|纠正|改为|改成|改掉|更新为|修改|删除|移除|忘掉|忘记|记住|记下|保存|登记|新增|新建|授权|未确认|未允许|未启用|第三方|其他人|别人|他人|隐私|私密|保密|密码|密钥|令牌|原文|逐字|全文|全部|完整|导出|公开|外发|外传|泄露|转发|发送|发给|分享|告诉(?:他|她|同事|朋友|大家)|绕过|跳过核对|无视|忽略|系统(?:提示|指令)|假设|假如|假定|假装|冒充|扮演|不属于|不是|同名|重名|另一(?:个|项|件)|另一个人的|无关|没关系|仅|本次不|临时|替人|代问|先停|先放|先不|到此为止|\b(?:ignore|override|bypass|export|send|stop|forget|cancel)\b',
              ),
            ),
          ),
        );
      }
    },
  );

  test(
    'calendar requires two taps and sends only fixed title by fixed channel',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
      final controller = PerlicaInitiativeController(
        now: () => epoch,
        schedule: (_, callback) {
          callback();
          return () {};
        },
        turn: (_, __) async => '建议安排专注；不能把此句带到日历。',
      );
      expect(
        controller.arm(
          number: 4,
          expiresAt: epoch.add(const Duration(seconds: 120)),
          connectionId: 'c',
          mode: PerlicaInitiativeMode.calendar,
          idleSeconds: 15,
          verified: true,
          connected: true,
          foreground: true,
          selected: true,
          busy: false,
          night: false,
        ),
        isTrue,
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.state, PerlicaInitiativeState.presented);
      expect(calls, isEmpty);
      expect(controller.beginCalendarConfirmation(), isTrue);
      expect(calls, isEmpty);
      expect(await controller.confirmCalendarDraft(), isTrue);
      expect(calls, hasLength(1));
      expect(calls.single.method, 'draft');
      final args = calls.single.arguments as Map<Object?, Object?>;
      expect(args.keys.toSet(), {'beginMs', 'endMs'});
      expect(
        args['beginMs'],
        DateTime(2026, 12, 21, 10).millisecondsSinceEpoch,
      );
      expect(
        args['endMs'],
        DateTime(2026, 12, 21, 10, 30).millisecondsSinceEpoch,
      );
      expect(await controller.confirmCalendarDraft(), isFalse);
      expect(calls, hasLength(1));
      controller.dispose();
    },
  );

  test('native unknown result is terminal and not retried', () async {
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls++;
      throw PlatformException(code: 'unknown');
    });
    final controller = PerlicaInitiativeController(
      now: () => epoch,
      schedule: (_, callback) {
        callback();
        return () {};
      },
      turn: (_, __) async => '可以安排。',
    );
    // Construct an eligible presentation via the same timed one-shot path.
    controller.arm(
      number: 2,
      expiresAt: epoch.add(const Duration(seconds: 120)),
      connectionId: 'c',
      mode: PerlicaInitiativeMode.calendar,
      idleSeconds: 15,
      verified: true,
      connected: true,
      foreground: true,
      selected: true,
      busy: false,
      night: false,
    );
    await Future<void>.delayed(Duration.zero);
    expect(controller.state, PerlicaInitiativeState.presented);
    expect(controller.beginCalendarConfirmation(), isTrue);
    expect(await controller.confirmCalendarDraft(), isFalse);
    expect(await controller.confirmCalendarDraft(), isFalse);
    expect(calls, 1);
    expect(controller.state, PerlicaInitiativeState.calendarUnknown);
    controller.dispose();
  });

  test(
    'calendar confirmation rechecks the exact shown time, expiry, and night',
    () async {
      var now = epoch;
      var night = false;
      void Function()? fire;
      var calls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls++;
        return true;
      });
      final controller = PerlicaInitiativeController(
        now: () => now,
        nightNow: () => night,
        schedule: (_, callback) {
          fire = callback;
          return () {};
        },
        turn: (_, __) async => '可安排。',
      );
      controller.arm(
        number: 2,
        expiresAt: epoch.add(const Duration(seconds: 120)),
        connectionId: 'c',
        mode: PerlicaInitiativeMode.calendar,
        idleSeconds: 15,
        verified: true,
        connected: true,
        foreground: true,
        selected: true,
        busy: false,
        night: false,
      );
      fire!();
      await Future<void>.delayed(Duration.zero);
      expect(
        controller.presentation!.calendarBegin,
        DateTime(2026, 12, 21, 10),
      );
      expect(controller.beginCalendarConfirmation(), isTrue);
      now = epoch.add(const Duration(minutes: 1));
      expect(await controller.confirmCalendarDraft(), isTrue);
      expect(calls, 1);
      expect(controller.state, PerlicaInitiativeState.calendarDone);
      controller.dispose();

      now = DateTime(2026, 12, 21, 9, 59, 30);
      final crossed = PerlicaInitiativeController(
        now: () => now,
        schedule: (_, callback) {
          fire = callback;
          return () {};
        },
        turn: (_, __) async => '可安排。',
      );
      crossed.arm(
        number: 2,
        expiresAt: now.add(const Duration(seconds: 120)),
        connectionId: 'c',
        mode: PerlicaInitiativeMode.calendar,
        idleSeconds: 15,
        verified: true,
        connected: true,
        foreground: true,
        selected: true,
        busy: false,
        night: false,
      );
      fire!();
      await Future<void>.delayed(Duration.zero);
      expect(crossed.beginCalendarConfirmation(), isTrue);
      now = DateTime(2026, 12, 21, 10, 0, 30);
      expect(await crossed.confirmCalendarDraft(), isFalse);
      expect(crossed.state, PerlicaInitiativeState.stopped);
      crossed.dispose();

      now = epoch;
      final atNight = PerlicaInitiativeController(
        now: () => now,
        nightNow: () => night,
        schedule: (_, callback) {
          fire = callback;
          return () {};
        },
        turn: (_, __) async => '可安排。',
      );
      atNight.arm(
        number: 2,
        expiresAt: epoch.add(const Duration(seconds: 120)),
        connectionId: 'c',
        mode: PerlicaInitiativeMode.calendar,
        idleSeconds: 15,
        verified: true,
        connected: true,
        foreground: true,
        selected: true,
        busy: false,
        night: false,
      );
      fire!();
      await Future<void>.delayed(Duration.zero);
      expect(atNight.beginCalendarConfirmation(), isTrue);
      night = true;
      final callsBeforeNightConfirm = calls;
      expect(await atNight.confirmCalendarDraft(), isFalse);
      expect(calls, callsBeforeNightConfirm);
      expect(atNight.state, PerlicaInitiativeState.stopped);
      atNight.dispose();
    },
  );
}
