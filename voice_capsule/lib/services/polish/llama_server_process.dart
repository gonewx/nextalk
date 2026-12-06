import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 启动子进程的函数（测试可替换）
typedef ProcessStarter = Future<Process> Function(
    String executable, List<String> args,
    {Map<String, String>? environment});

/// llama-server 启动失败
class LlamaStartException implements Exception {
  final String message;
  LlamaStartException(this.message);

  @override
  String toString() => 'LlamaStartException: $message';
}

/// llama-server 子进程管理：按需启动、健康检查、空闲退出、残留清理。
///
/// 所有配置由构造参数传入，本类不读取 SettingsService / ModelManager 单例。
class LlamaServerProcess {
  LlamaServerProcess({
    required String binaryPath,
    required String? Function() modelPath,
    required int threads,
    required Duration idleExit,
    String? socketPath,
    String? pidFilePath,
    ProcessStarter? starter,
    Duration readyTimeout = const Duration(seconds: 30),
  })  : _binaryPath = binaryPath,
        _modelPath = modelPath,
        _threads = threads,
        _idleExit = idleExit,
        _socketPath = socketPath ?? _defaultRuntimePath('sock'),
        _pidFilePath = pidFilePath ?? _defaultRuntimePath('pid'),
        _starter = starter ?? _defaultStarter,
        _readyTimeout = readyTimeout;

  final String _binaryPath;
  final String? Function() _modelPath;
  final int _threads;
  final Duration _idleExit;
  final String _socketPath;
  final String _pidFilePath;
  final ProcessStarter _starter;
  final Duration _readyTimeout;

  static const Duration _pollInterval = Duration(milliseconds: 100);
  static const Duration _killGrace = Duration(seconds: 2);

  Process? _process;
  bool _ready = false;
  Future<void>? _starting;
  Future<void>? _stopping;
  Timer? _idleTimer;

  /// stop() 递增，用于让进行中的启动流程感知已被取消
  int _generation = 0;

  bool get isRunning => _process != null && _ready;

  String get socketPath => _socketPath;

  /// 默认二进制路径：环境变量 NEXTALK_LLAMA_SERVER 优先，否则为可执行文件旁的 lib/llama/llama-server
  static String defaultBinaryPath() {
    final env = Platform.environment['NEXTALK_LLAMA_SERVER'];
    if (env != null && env.isNotEmpty) return env;
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    return '$exeDir/lib/llama/llama-server';
  }

  static String _defaultRuntimePath(String ext) {
    final runtimeDir = Platform.environment['XDG_RUNTIME_DIR'];
    if (runtimeDir != null && runtimeDir.isNotEmpty) {
      return '$runtimeDir/nextalk-llm.$ext';
    }
    return '/tmp/nextalk-llm-${_uid()}.$ext';
  }

  static String _uid() {
    try {
      for (final line in File('/proc/self/status').readAsLinesSync()) {
        if (line.startsWith('Uid:')) {
          return line.substring(4).trim().split(RegExp(r'\s+')).first;
        }
      }
    } catch (_) {}
    return 'unknown';
  }

  static Future<Process> _defaultStarter(String executable, List<String> args,
          {Map<String, String>? environment}) =>
      Process.start(executable, args, environment: environment);

  /// 确保子进程已启动并就绪；并发调用只启动一次
  Future<void> ensureRunning() {
    if (isRunning) return Future.value();
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  Future<void> _start() async {
    final gen = _generation;
    // 等待进行中的 stop() 结束，否则它稍后会删掉新进程的 socket/pid 文件
    while (_stopping != null) {
      await _stopping;
    }
    if (gen != _generation) {
      throw LlamaStartException('stopped during startup');
    }
    final model = _modelPath();
    if (model == null) {
      throw LlamaStartException('polish model not found');
    }

    await _cleanupStale();

    final binDir = File(_binaryPath).parent.path;
    final oldLd = Platform.environment['LD_LIBRARY_PATH'];
    final env = {
      'LD_LIBRARY_PATH':
          oldLd == null || oldLd.isEmpty ? binDir : '$binDir:$oldLd',
    };
    final args = [
      '-m', model,
      '-t', '$_threads',
      '-c', '4096',
      '--host', _socketPath,
      '--no-webui',
      '--log-disable',
    ];

    final Process proc;
    try {
      proc = await _starter(_binaryPath, args, environment: env);
    } catch (e) {
      throw LlamaStartException('failed to start llama-server: $e');
    }
    // 排空输出，避免管道写满阻塞子进程
    proc.stdout.drain<void>().catchError((_) {});
    proc.stderr.drain<void>().catchError((_) {});

    _process = proc;
    _ready = false;
    if (gen != _generation) {
      // 启动过程中被 stop()，结束刚启动的进程
      await stop();
      throw LlamaStartException('stopped during startup');
    }
    var exited = false;
    unawaited(proc.exitCode.then((_) {
      exited = true;
      if (identical(_process, proc)) {
        _process = null;
        _ready = false;
        _idleTimer?.cancel();
        _idleTimer = null;
      }
    }));
    try {
      File(_pidFilePath).writeAsStringSync('${proc.pid}');
    } catch (_) {}

    final deadline = DateTime.now().add(_readyTimeout);
    while (true) {
      if (gen != _generation) {
        throw LlamaStartException('stopped during startup');
      }
      if (exited) {
        await stop();
        throw LlamaStartException('llama-server exited during startup');
      }
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) break;
      if (await _healthOk(remaining)) {
        if (gen != _generation || exited) continue;
        _ready = true;
        touch();
        return;
      }
      final wait = remaining < _pollInterval ? remaining : _pollInterval;
      await Future<void>.delayed(wait);
    }
    await stop();
    throw LlamaStartException(
        'llama-server not ready within ${_readyTimeout.inMilliseconds}ms');
  }

  Future<bool> _healthOk(Duration timeout) async {
    final limit = timeout < const Duration(seconds: 2)
        ? timeout
        : const Duration(seconds: 2);
    final client = createClient()..connectionTimeout = limit;
    try {
      final req = await client
          .getUrl(Uri.parse('http://localhost/health'))
          .timeout(limit);
      final resp = await req.close().timeout(limit);
      final body = await resp.transform(utf8.decoder).join().timeout(limit);
      return resp.statusCode == 200 && body.contains('ok');
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 返回经 Unix socket 连接 llama-server 的 HttpClient
  HttpClient createClient() {
    final path = _socketPath;
    return HttpClient()
      ..connectionFactory = (uri, proxyHost, proxyPort) => Socket.startConnect(
          InternetAddress(path, type: InternetAddressType.unix), 0);
  }

  /// 重置空闲计时器（每次请求开始和结束时调用）
  void touch() {
    _idleTimer?.cancel();
    _idleTimer = null;
    if (_process == null) return;
    _idleTimer = Timer(_idleExit, () {
      _idleTimer = null;
      unawaited(stop());
    });
  }

  /// 结束子进程：先 SIGTERM，2 秒后仍未退出再 SIGKILL；删除 socket 和 pid 文件
  Future<void> stop() {
    _generation++;
    _idleTimer?.cancel();
    _idleTimer = null;
    final proc = _process;
    _process = null;
    _ready = false;
    if (proc == null) return _stopping ?? Future.value();
    late final Future<void> f;
    f = _terminate(proc).whenComplete(() {
      if (identical(_stopping, f)) _stopping = null;
    });
    return _stopping = f;
  }

  Future<void> _terminate(Process proc) async {
    // 若有更早的 stop() 尚未结束，等它删完文件再继续
    final previous = _stopping;
    proc.kill(ProcessSignal.sigterm);
    try {
      await proc.exitCode.timeout(_killGrace);
    } on TimeoutException {
      proc.kill(ProcessSignal.sigkill);
      try {
        await proc.exitCode.timeout(_killGrace);
      } on TimeoutException {
        // 放弃等待
      }
    }
    if (previous != null) await previous;
    _deleteQuietly(_socketPath);
    _deleteQuietly(_pidFilePath);
  }

  /// 启动前清理：结束 pid 文件里仍存活的 llama-server，删除残留 socket
  Future<void> _cleanupStale() async {
    final pidFile = File(_pidFilePath);
    if (pidFile.existsSync()) {
      final pid = int.tryParse(pidFile.readAsStringSync().trim());
      if (pid != null && pid > 0 && _isLlamaServer(pid)) {
        Process.killPid(pid, ProcessSignal.sigterm);
        final deadline = DateTime.now().add(_killGrace);
        while (_isAlive(pid) && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        if (_isAlive(pid)) Process.killPid(pid, ProcessSignal.sigkill);
      }
      _deleteQuietly(_pidFilePath);
    }
    _deleteQuietly(_socketPath);
  }

  static bool _isLlamaServer(int pid) {
    try {
      final raw = File('/proc/$pid/cmdline').readAsBytesSync();
      return String.fromCharCodes(raw).contains('llama-server');
    } catch (_) {
      return false;
    }
  }

  static bool _isAlive(int pid) {
    try {
      final stat = File('/proc/$pid/stat').readAsStringSync();
      // 僵尸进程视为已退出
      final state = stat.substring(stat.lastIndexOf(')') + 2).split(' ').first;
      return state != 'Z';
    } catch (_) {
      return false;
    }
  }

  static void _deleteQuietly(String path) {
    // socket 文件不是普通文件，File.existsSync 会返回 false，直接 unlink
    if (FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return;
    }
    try {
      File(path).deleteSync();
    } catch (_) {}
  }
}
