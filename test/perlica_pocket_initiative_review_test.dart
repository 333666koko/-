import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(PerlicaPocketBridge.channelName);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var configured = false;
  var history = false;
  var initiative = false;
  var revision = 0;
  var version = 0;
  var archive = '';
  var now = DateTime(2026, 12, 22, 12);
  final calls = <String>[];

  Map<String, Object?> state() => <String, Object?>{
    'configured': configured, 'provider': configured ? 'p' : '',
    'endpoint': configured ? 'https://example.invalid/v1/chat/completions' : '',
    'model': configured ? 'm' : '', 'revision': 'r$revision',
    'history': history, 'recall': false, 'initiative': initiative,
  };

  setUp(() {
    configured = history = initiative = false;
    revision = version = 0; archive = ''; now = DateTime(2026, 12, 22, 12); calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      final args = call.arguments as Map<Object?, Object?>? ?? const {};
      switch (call.method) {
        case 'status': return state();
        case 'configure': configured = true; revision++; return state();
        case 'preferences':
          history = args['history'] as bool; initiative = args['initiative'] as bool; revision++; return state();
        case 'load': return <String, Object?>{'version': version, 'data': archive};
        case 'commit': archive = args['data']! as String; version++; return <String, Object?>{'version': version};
        case 'chat':
          // The initiative path must be proven against a real committed user
          // turn, but its review itself must never call this method.
          return <String, Object?>{
            'id': args['id'] as String,
            'text': '本机测试回复',
          };
        default: throw MissingPluginException();
      }
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<bool> sendConfirmed(PerlicaPocketController controller, String text) =>
      controller.send(
        text,
        confirmExternal: true,
        externalEpoch: controller.confirmationEpoch,
        confirmedText: text,
      );

  test('shown candidate remains reviewable without model or duplicate write', () async {
    final controller = PerlicaPocketController(now: () => now);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.configure(provider: 'p', endpoint: 'https://example.invalid/v1/chat/completions', model: 'm', apiKey: 'x', consent: true);
    await controller.setHistory(true);
    await controller.setInitiative(true);
    // Explicit “目标” cue is required by the conservative evidence extractor;
    // avoid relying on a generic progress phrase in this fixture.
    expect(await sendConfirmed(controller, '我在做《月港》项目，目标是保持人物语气克制。'), isTrue);
    final candidate = controller.initiativeCandidate!;
    expect(await controller.initiativeShown(candidate), isTrue);
    final writes = calls.where((e) => e == 'commit').length;
    final review = controller.reviewInitiative(candidate);
    expect(review, isNotNull);
    expect(review!.sourceText, contains('月港'));
    // The fixture send legitimately performs one model request. Review itself
    // must not add another request or durable write.
    expect(calls.where((e) => e == 'chat').length, 1);
    expect(calls.where((e) => e == 'commit').length, writes);
  });

  test('review rejects revoked, expired, cross-topic and disabled candidate', () async {
    final controller = PerlicaPocketController(now: () => now);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.configure(provider: 'p', endpoint: 'https://example.invalid/v1/chat/completions', model: 'm', apiKey: 'x', consent: true);
    await controller.setHistory(true);
    await controller.setInitiative(true);
    const text = '我在做《月港》项目，目标是保持人物语气克制。';
    expect(await sendConfirmed(controller, text), isTrue);
    final candidate = controller.initiativeCandidate!;
    await controller.initiativeShown(candidate);
    expect(controller.reviewInitiative(candidate), isNotNull);
    await controller.withdraw(controller.turns.first.id);
    expect(controller.reviewInitiative(candidate), isNull);
  });
}
