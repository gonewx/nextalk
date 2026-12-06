import 'dart:async';
import 'dart:io';

/// 一组信号订阅，cancel 时全部取消
class ExitSignalWatch {
  ExitSignalWatch._(this._subs);
  final List<StreamSubscription<ProcessSignal>> _subs;

  Future<void> cancel() async {
    for (final s in _subs) {
      await s.cancel();
    }
  }
}

/// 收到 SIGTERM/SIGINT 时先运行 cleanup（例如结束 llama-server），再退出进程。
///
/// 收到信号后立刻启动 [bound] 的硬期限计时器：cleanup 卡住或抛异常都不影响退出，
/// 退出最多晚 [bound]。重复的信号不会再次运行 cleanup，exit 只调用一次。
ExitSignalWatch watchExitSignals({
  required Future<void> Function() cleanup,
  List<Stream<ProcessSignal>>? signals,
  void Function(int code) exit = _exitProcess,
  Duration bound = const Duration(seconds: 3),
}) {
  var handling = false;
  var exited = false;
  void exitOnce() {
    if (exited) return;
    exited = true;
    exit(0);
  }

  Future<void> handle(ProcessSignal _) async {
    if (handling) return;
    handling = true;
    final deadline = Timer(bound, exitOnce);
    try {
      await cleanup().timeout(bound);
    } catch (_) {}
    deadline.cancel();
    exitOnce();
  }

  final streams = signals ??
      [ProcessSignal.sigterm.watch(), ProcessSignal.sigint.watch()];
  return ExitSignalWatch._([for (final s in streams) s.listen(handle)]);
}

void _exitProcess(int code) => exit(code);
