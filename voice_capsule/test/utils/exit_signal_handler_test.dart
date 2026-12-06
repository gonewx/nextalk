import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/utils/exit_signal_handler.dart';

void main() {
  test('signal runs cleanup then exits', () async {
    final signals = StreamController<ProcessSignal>();
    final events = <String>[];
    final exited = Completer<int>();
    final sub = watchExitSignals(
      signals: [signals.stream],
      cleanup: () async => events.add('cleanup'),
      exit: (code) {
        events.add('exit');
        exited.complete(code);
      },
    );
    signals.add(ProcessSignal.sigterm);
    expect(await exited.future.timeout(const Duration(seconds: 1)), 0);
    expect(events, ['cleanup', 'exit']);
    await sub.cancel();
  });

  test('cleanup that never completes still exits within the bound', () async {
    final signals = StreamController<ProcessSignal>();
    final exited = Completer<int>();
    final sw = Stopwatch()..start();
    final sub = watchExitSignals(
      signals: [signals.stream],
      cleanup: () => Completer<void>().future,
      exit: exited.complete,
      bound: const Duration(milliseconds: 200),
    );
    signals.add(ProcessSignal.sigint);
    await exited.future.timeout(const Duration(seconds: 2));
    expect(sw.elapsedMilliseconds, lessThan(1000));
    await sub.cancel();
  });

  test('cleanup that throws still exits', () async {
    final signals = StreamController<ProcessSignal>();
    final exited = Completer<int>();
    final sub = watchExitSignals(
      signals: [signals.stream],
      cleanup: () async => throw StateError('boom'),
      exit: exited.complete,
    );
    signals.add(ProcessSignal.sigterm);
    await exited.future.timeout(const Duration(seconds: 1));
    await sub.cancel();
  });

  test('second signal does not run cleanup twice', () async {
    final a = StreamController<ProcessSignal>();
    final b = StreamController<ProcessSignal>();
    var cleanups = 0;
    var exits = 0;
    final gate = Completer<void>();
    final sub = watchExitSignals(
      signals: [a.stream, b.stream],
      cleanup: () {
        cleanups++;
        return gate.future;
      },
      exit: (_) => exits++,
    );
    a.add(ProcessSignal.sigterm);
    b.add(ProcessSignal.sigint);
    await Future<void>.delayed(Duration.zero);
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(cleanups, 1);
    expect(exits, 1);
    await sub.cancel();
  });
}
