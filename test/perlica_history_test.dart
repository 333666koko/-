import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/perlica_history.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.luna.luna/perlica_history');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'uses a fail-closed MethodChannel contract and parses status/entries',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'getStatus':
            return {
              'enabled': true,
              'consented': true,
              'count': 1,
              'latestAtMs': 42,
            };
          case 'loadEntries':
            return [
              {'atMs': 42, 'userText': '你好', 'assistantText': '你好，我是小佩'},
            ];
          case 'saveSuccessfulPair':
            return true;
          case 'setEnabled':
          case 'clear':
            return true;
        }
        throw MissingPluginException();
      });

      final status = await PerlicaHistory.status();
      expect(status.enabled, isTrue);
      expect(status.consented, isTrue);
      expect(status.count, 1);
      final entries = await PerlicaHistory.loadEntries();
      expect(entries.single.userText, '你好');
      expect(entries.single.assistantText, '你好，我是小佩');
      expect(
        await PerlicaHistory.saveSuccessfulPair(
          userText: 'u',
          assistantText: 'a',
          ordinaryText: true,
          resultKnown: true,
        ),
        isTrue,
      );
      await PerlicaHistory.setEnabled(false);
      await PerlicaHistory.clear();
      expect(calls.map((call) => call.method), [
        'getStatus',
        'loadEntries',
        'saveSuccessfulPair',
        'setEnabled',
        'clear',
      ]);
    },
  );

  test('rejects malformed native replies', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getStatus') {
        return {'enabled': true, 'consented': true, 'count': 'one'};
      }
      return true;
    });
    await expectLater(
      PerlicaHistory.status(),
      throwsA(
        isA<PlatformException>().having(
          (error) => error.code,
          'code',
          'INVALID_PERLICA_HISTORY_RESPONSE',
        ),
      ),
    );
  });

  test(
    'synthetic and incomplete pairs are explicitly refused by caller flags',
    () async {
      Map<Object?, Object?>? args;
      messenger.setMockMethodCallHandler(channel, (call) async {
        args = call.arguments as Map<Object?, Object?>;
        return false;
      });
      expect(
        await PerlicaHistory.saveSuccessfulPair(
          userText: 'u',
          assistantText: 'a',
          isSynthetic: true,
        ),
        isFalse,
      );
      expect(args!['isSynthetic'], isTrue);
      expect(args!['ordinaryText'], isFalse);
      expect(args!['resultKnown'], isFalse);
    },
  );
}
