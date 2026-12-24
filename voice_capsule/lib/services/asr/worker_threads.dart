import 'dart:io';

/// 执行 [load]，把它新建的、和界面线程同名的线程改名
///
/// onnxruntime 的工作线程继承创建者的名字 io.flutter.ui。看门狗
/// (engine_liveness.c) 和 nextalk-toggle 靠这个名字判断界面是否还活着，
/// 不改名的话界面死了也会一直被当成正常。
T nameWorkerThreads<T>(T Function() load, {String taskDir = '/proc/self/task'}) {
  final before = _uiThreads(taskDir);
  try {
    return load();
  } finally {
    for (final path in _uiThreads(taskDir).difference(before)) {
      try {
        File(path).writeAsStringSync('nextalk-asr');
      } catch (_) {/* 线程刚退出 */}
    }
  }
}

Set<String> _uiThreads(String taskDir) {
  final result = <String>{};
  try {
    for (final thread in Directory(taskDir).listSync(followLinks: false)) {
      final path = '${thread.path}/comm';
      try {
        if (File(path).readAsStringSync().trim() == 'io.flutter.ui') {
          result.add(path);
        }
      } catch (_) {/* 线程刚退出 */}
    }
  } catch (_) {/* 读不到 /proc 时不影响加载 */}
  return result;
}
