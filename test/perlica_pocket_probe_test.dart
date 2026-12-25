import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(PerlicaPocketBridge.channelName);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const saved = 'https://saved.example.invalid/custom/v1/chat/completions';
  const draft = 'https://draft.example.invalid:8443/other/chat/completions';
  const placeholder = 'fixture-placeholder';
  late List<MethodCall> calls;
  late bool configured;
  late bool history;
  late String currentEndpoint;
  late int revision;
  late FutureOr<Object?> Function(MethodCall, Map<Object?, Object?>) probeReply;

  Map<String, Object?> state() => <String, Object?>{
    'configured': configured,
    'provider': configured ? 'fixture' : '',
    'endpoint': configured ? currentEndpoint : '',
    'model': configured ? 'saved-model' : '',
    'revision': 'r$revision',
    'history': history,
    'recall': false,
    'initiative': false,
  };

  setUp(() {
    calls = <MethodCall>[];
    configured = true;
    history = false;
    currentEndpoint = saved;
    revision = 1;
    probeReply = (call, args) => <String, Object?>{
      'id': args['id'],
      if (call.method == 'discoverModels') 'models': ['vendor/text-1'] else 'ok': true,
    };
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      final args = (call.arguments as Map<Object?, Object?>?) ?? const {};
      switch (call.method) {
        case 'status':
          return state();
        case 'configure':
          expect(args['revision'], 'r$revision');
          expect(args['consent'], isTrue);
          revision++;
          configured = true;
          currentEndpoint = args['endpoint']! as String;
          return state();
        case 'preferences':
          expect(args['revision'], 'r$revision');
          revision++;
          history = args['history'] as bool;
          return state();
        case 'load':
          expect(args['revision'], 'r$revision');
          return {'version': 0, 'data': ''};
        case 'discoverModels':
        case 'testModel':
          expect(args['revision'], 'r$revision');
          expect(args['consent'], isTrue);
          expect(args['id'], startsWith('model-'));
          expect(args.keys, unorderedEquals(<String>[
            'revision', 'id', 'endpoint', 'apiKey', 'consent',
            if (call.method == 'testModel') 'model',
          ]));
          return await probeReply(call, args);
        case 'cancelModelProbe':
          expect(args.keys, ['id']);
          return null;
        default:
          fail('Unexpected Pocket bridge operation: ${call.method}');
      }
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<PerlicaPocketController> open() async {
    final controller = PerlicaPocketController();
    addTearDown(controller.dispose);
    await controller.initialize();
    return controller;
  }

  Iterable<String> methods() => calls.map((call) => call.method);
  Map<Object?, Object?> argumentsFor(String method) =>
      calls.lastWhere((call) => call.method == method).arguments as Map<Object?, Object?>;

  test('draft probes are isolated, explicit, read-only and available before setup', () async {
    configured = false;
    final controller = await open();
    expect(methods(), ['status']);
    expect(controller.ready, isFalse);
    expect(await controller.discoverModels(endpoint: draft, apiKey: placeholder), ['vendor/text-1']);
    expect(await controller.testModel(endpoint: draft, apiKey: placeholder, model: 'vendor/text-1'), isTrue);
    expect(methods(), ['status', 'discoverModels', 'testModel']);
    final discover = argumentsFor('discoverModels');
    final test = argumentsFor('testModel');
    expect(discover['endpoint'], draft);
    expect(test['endpoint'], draft);
    expect(test['model'], 'vendor/text-1');
    expect(discover['id'], isNot(test['id']));
    expect(controller.configured, isFalse);
    expect(controller.turns, isEmpty);
    expect(controller.confirmationEpoch, isNull);
    expect(controller.status, '未配置（离线）');
  });

  test('missing key never uses another address or changes existing authorization', () async {
    final controller = await open();
    final epoch = controller.confirmationEpoch;
    for (final endpoint in [draft, '$saved/', ' $saved', saved.replaceFirst('/custom/', '/alt/')]) {
      expect(await controller.discoverModels(endpoint: endpoint, apiKey: ''), isEmpty);
      expect(await controller.testModel(endpoint: endpoint, apiKey: '', model: 'vendor/text-1'), isFalse);
    }
    expect(methods(), ['status']);
    expect(await controller.discoverModels(endpoint: saved, apiKey: ''), ['vendor/text-1']);
    expect(argumentsFor('discoverModels')['apiKey'], '');
    expect(await controller.testModel(endpoint: saved, apiKey: '', model: 'vendor/text-1'), isTrue);
    expect(argumentsFor('testModel')['apiKey'], '');
    expect(methods(), ['status', 'discoverModels', 'testModel']);
    expect(controller.confirmationEpoch, epoch);
    expect(controller.needsConfirmation, isTrue);
    expect(controller.turns, isEmpty);
  });

  test('reject unsafe endpoints, model payloads and malformed credentials before dispatch', () async {
    final controller = await open();
    for (final endpoint in [
      'http://saved.example.invalid/chat/completions', 'https://saved.example.invalid/v1',
      'https://@saved.example.invalid/chat/completions', '$saved?query=yes', '$saved#fragment',
      '$saved\n', 'https://saved.example.invalid/\\other/chat/completions',
      'https://saved.example.invalid/base//chat/completions',
      'https://saved.example.invalid/base/%2F../chat/completions',
    ]) {
      expect(await controller.discoverModels(endpoint: endpoint, apiKey: placeholder), isEmpty);
    }
    for (final model in ['', 'bad model', 'some\n', 'my-$placeholder', 'password:fake', 'a\u202e/b']) {
      expect(await controller.testModel(endpoint: draft, apiKey: placeholder, model: model), isFalse);
    }
    expect(await controller.discoverModels(endpoint: draft, apiKey: 'a\r\nb'), isEmpty);
    expect(methods(), ['status']);
  });

  test('filters reflected input and sensitive IDs; returns an immutable bounded catalog', () async {
    final controller = await open();
    probeReply = (_, args) => <String, Object?>{
      'id': args['id'],
      'models': [
        'vendor/text-1', 'vendor/text-1', 'cloud.text-v2@20241022', 'x/$placeholder',
        'x/${placeholder.toUpperCase()}', 'line\n', 7, null, 'x/secret:unsafe',
        'data:text/plain', 'x\u202ey', 'https://bad.example.invalid/a', 'x' * 129,
      ],
    };
    final models = await controller.discoverModels(endpoint: draft, apiKey: placeholder);
    expect(models, ['vendor/text-1', 'cloud.text-v2@20241022']);
    expect(() => models.add('x'), throwsUnsupportedError);
    probeReply = (_, args) => <String, Object?>{
      'id': args['id'], 'models': List<String>.generate(101, (i) => 'model-$i'),
    };
    expect(await controller.discoverModels(endpoint: draft, apiKey: placeholder), isEmpty);
  });

  test('mismatched replies and provider errors are silent typed failures without retry', () async {
    final controller = await open();
    probeReply = (_, args) => <String, Object?>{'id': 'old-id', 'ok': true};
    expect(await controller.testModel(endpoint: draft, apiKey: placeholder, model: 'vendor/text-1'), isFalse);
    probeReply = (_, args) => <String, Object?>{'id': args['id'], 'ok': true, 'raw': placeholder};
    expect(await controller.testModel(endpoint: draft, apiKey: placeholder, model: 'vendor/text-1'), isFalse);
    probeReply = (_, args) => throw PlatformException(code: 'something', message: placeholder);
    expect(await controller.discoverModels(endpoint: draft, apiKey: placeholder), isEmpty);
    expect(controller.status, isNot(contains(placeholder)));
    expect(methods().where((name) => name == 'testModel'), hasLength(2));
    expect(methods().where((name) => name == 'discoverModels'), hasLength(1));
  });

  for (final invalidator in ['draft', 'stop', 'background', 'configure']) {
    test('$invalidator invalidates an in-flight probe and discards its late result', () async {
      final controller = await open();
      final started = Completer<String>();
      final reply = Completer<Map<String, Object?>>();
      probeReply = (_, args) {
        started.complete(args['id']! as String);
        return reply.future;
      };
      final models = controller.discoverModels(endpoint: draft, apiKey: placeholder);
      final id = await started.future;
      expect(controller.busy, isTrue);
      expect(await controller.testModel(endpoint: draft, apiKey: placeholder, model: 'vendor/text-1'), isFalse);
      final epoch = controller.confirmationEpoch;
      switch (invalidator) {
        case 'draft':
          controller.cancelModelProbe();
          expect(controller.confirmationEpoch, epoch);
        case 'stop':
          await controller.stop();
        case 'background':
          await controller.background();
          expect(await controller.discoverModels(endpoint: draft, apiKey: placeholder), isEmpty);
        case 'configure':
          await controller.configure(provider: 'fixture', endpoint: draft, model: 'saved-model',
              apiKey: placeholder, consent: true);
          expect(controller.endpoint, draft);
      }
      expect(await models, isEmpty);
      reply.complete(<String, Object?>{'id': id, 'models': ['stale-text-1']});
      expect(argumentsFor('cancelModelProbe')['id'], id);
      expect(controller.busy, isFalse);
      expect(controller.turns, isEmpty);
      expect(methods().where((name) => name == 'discoverModels'), hasLength(1));
      expect(methods().where((name) => name == 'testModel'), isEmpty);
    });
  }

  test('a settings permission change supersedes a pending test without losing status', () async {
    final controller = await open();
    final started = Completer<String>();
    final reply = Completer<Map<String, Object?>>();
    probeReply = (_, args) {
      started.complete(args['id']! as String);
      return reply.future;
    };
    final pending = controller.testModel(endpoint: saved, apiKey: '', model: 'vendor/text-1');
    final id = await started.future;
    await controller.setHistory(true);
    final latestStatus = controller.status;
    reply.complete(<String, Object?>{'id': id, 'ok': true});
    expect(await pending, isFalse);
    expect(argumentsFor('cancelModelProbe')['id'], id);
    expect(controller.historyEnabled, isTrue);
    expect(controller.status, latestStatus);
    expect(methods(), ['status', 'testModel', 'cancelModelProbe', 'preferences', 'load']);
  });

  testWidgets('expired probe cancels once and ignores a late platform reply', (tester) async {
    final controllerFuture = open();
    await tester.pump();
    final controller = await controllerFuture;
    final reply = Completer<Map<String, Object?>>();
    probeReply = (_, args) => reply.future;
    final pending = controller.testModel(endpoint: draft, apiKey: placeholder, model: 'vendor/text-1');
    await tester.pump();
    expect(controller.busy, isTrue);
    await tester.pump(const Duration(seconds: 20));
    expect(await pending, isFalse);
    final id = argumentsFor('testModel')['id'];
    expect(argumentsFor('cancelModelProbe')['id'], id);
    reply.complete(<String, Object?>{'id': id, 'ok': true});
    await tester.pump();
    expect(controller.busy, isFalse);
    expect(methods(), ['status', 'testModel', 'cancelModelProbe']);
  });
}
