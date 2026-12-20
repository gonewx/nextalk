import 'dart:async';

import 'diagnostic_logger.dart';

/// 一次提交一个观察对象。异步分支通过 Zone 共享，互不覆盖，不持有用户文字或目标。
class InputTrace {
  static final _key = Object();
  static int _next = DateTime.now().microsecondsSinceEpoch;
  static InputTrace? get current => Zone.current[_key] as InputTrace?;
  InputTrace({this.steps});
  // 仅隔离测试驱动收集完整阶段，正式应用不保留列表。
  final List<Map<String, Object>>? steps;
  final id = (++_next).toString();
  final _clock = Stopwatch()..start();
  int _last = 0;
  String backend = 'none';
  String stage = 'focus';
  String? failure;

  Future<T> run<T>(Future<T> Function() action) =>
      runZoned(action, zoneValues: {_key: this});

  void mark(String step, String result, {String? route, String? level}) {
    if (route != null) backend = route;
    stage = step;
    final ms = _clock.elapsedMilliseconds;
    final warning =
        !const {'start', 'ok', 'submitted', 'cancelled'}.contains(result);
    if (warning && step != 'finish' && level != 'DEBUG') {
      if (step != 'restore' || failure == null) failure = '$step.$result';
    }
    steps?.add({
      'stage': step,
      'result': result,
      'backend': backend,
      'elapsed_ms': ms,
      'stage_ms': ms - _last
    });
    final severity = level ??
        (warning
            ? 'WARN'
            : step == 'finish'
                ? 'INFO'
                : 'DEBUG');
    DiagnosticLogger.instance.log(severity, 'Input',
        'id=$id backend=$backend stage=$step result=$result elapsed_ms=$ms stage_ms=${ms - _last}');
    _last = ms;
  }
}
