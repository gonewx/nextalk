import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/asr/worker_threads.dart';

/// 看门狗和 nextalk-toggle 靠 io.flutter.ui 这个线程名判断界面是否还活着
void main() {
  late Directory task;
  setUp(() => task = Directory.systemTemp.createTempSync('nextalk_task_'));
  tearDown(() => task.deleteSync(recursive: true));

  void thread(int id, String name) => File('${task.path}/$id/comm')
    ..createSync(recursive: true)
    ..writeAsStringSync('$name\n');
  String name(int id) =>
      File('${task.path}/$id/comm').readAsStringSync().trim();

  test('加载时新建的同名线程改名，界面线程和别的线程不变', () {
    thread(1, 'nextalk');
    thread(2, 'io.flutter.ui');
    expect(
        nameWorkerThreads(() {
          thread(3, 'io.flutter.ui');
          thread(4, 'DartWorker');
          return 7;
        }, taskDir: task.path),
        7);
    expect(name(2), 'io.flutter.ui');
    expect(name(3), 'nextalk-asr');
    expect(name(4), 'DartWorker');
  });

  test('加载抛异常时照样改名', () {
    thread(2, 'io.flutter.ui');
    expect(
        () => nameWorkerThreads(() {
              thread(3, 'io.flutter.ui');
              throw StateError('x');
            }, taskDir: task.path),
        throwsStateError);
    expect(name(3), 'nextalk-asr');
  });

  test('读不到线程列表时照常加载', () {
    expect(nameWorkerThreads(() => 1, taskDir: '${task.path}/没有'), 1);
  });
}
