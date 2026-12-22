import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// 诊断文件仅供本机排查。可分享报告从固定字段重新构建，绝不复制原始日志。
class DiagnosticLogger {
  DiagnosticLogger._();

  static final instance = DiagnosticLogger._();
  @visibleForTesting
  static String? dataHomeOverride;

  static String get _root {
    final xdg = Platform.environment['XDG_DATA_HOME'];
    return dataHomeOverride ??
        (xdg != null && xdg.startsWith('/')
            ? xdg
            : '${Platform.environment['HOME']}/.local/share');
  }

  static String get logPath => '$_root/nextalk/logs/diagnostic.log';
  static const maxBytes = 1024 * 1024;
  static const maxBackups = 3;
  static const retention = Duration(days: 7);
  static const levelDebug = 'DEBUG',
      levelInfo = 'INFO',
      levelWarn = 'WARN',
      levelError = 'ERROR',
      levelFatal = 'FATAL';
  static const _levels = [
    levelDebug,
    levelInfo,
    levelWarn,
    levelError,
    levelFatal
  ];
  static String get threshold {
    final value = Platform.environment['NEXTALK_LOG_LEVEL']?.toUpperCase();
    return _levels.contains(value) ? value! : levelInfo;
  }

  bool get isInitialized => _initializedPath == logPath;
  String? _initializedPath;
  DateTime? _lastCleanup;
  bool _reportedFailure = false;

  static bool enabled(String level, {String? minimum}) =>
      _levels.indexOf(level) >= _levels.indexOf(minimum ?? threshold);

  // 主界面的旧 print 不写入文件。命令行输出在主应用 Zone 之外。
  static String sanitize(String value) => value
      .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ')
      .replaceAll(RegExp(r'https?://\S+|file:/\S+|(?:/[^/\s]+)+'), '<path>')
      .replaceAll(RegExp(r'bearer\s+\S+', caseSensitive: false), 'Bearer ***')
      .replaceAll(
          RegExp(
              r'''(?:api[_-]?key|authorization|token|password|secret|clipboard|transcript|text|application|window|app)\b["']?\s*[:=].*''',
              caseSensitive: false),
          '<redacted>')
      .replaceAll(RegExp(r'\bsk-[a-zA-Z0-9_-]+'), '***');

  Future<void> initialize() async {
    if (isInitialized) return;
    try {
      final file = File(logPath);
      await _privateDir(file.parent);
      _cleanup(file, DateTime.now());
      _initializedPath = logPath;
      info('DiagnosticLogger', '日志系统初始化完成');
    } on FileSystemException {
      _failure();
    } on ProcessException {
      _failure();
    }
  }

  static Future<void> _privateDir(Directory dir) async {
    if (FileSystemEntity.isLinkSync(dir.path)) throw FileSystemException();
    await dir.create(recursive: true);
    if ((dir.statSync().mode & 63) != 0) {
      final result =
          await Process.run('/usr/bin/chmod', ['700', '--', dir.path]);
      if (result.exitCode != 0) throw FileSystemException();
    }
  }

  void _failure() {
    if (_reportedFailure) return;
    _reportedFailure = true;
    try {
      stderr.writeln('Nextalk 诊断文件不可写，应用继续运行。');
    } catch (_) {}
  }

  // 同时处理旧版的时间戳备份，只删除诊断日志自己的文件。
  void _cleanup(File file, DateTime now) {
    _lastCleanup = now;
    final backups = file.parent
        .listSync(followLinks: false)
        .whereType<File>()
        .where((f) => RegExp(r'^diagnostic\.log(?:_[0-9T:.-]+\.bak|\.[1-3])$')
            .hasMatch(f.uri.pathSegments.last))
        .toList()
      ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    for (final (index, backup) in backups.indexed) {
      if (index >= maxBackups ||
          now.difference(backup.lastModifiedSync()) >= retention) {
        backup.deleteSync();
      }
    }
    if (file.existsSync() &&
        now.difference(file.lastModifiedSync()) >= retention) {
      file.deleteSync();
    }
  }

  void log(String level, String tag, String message) {
    if (!enabled(level)) return;
    try {
      final file = File(logPath);
      if (FileSystemEntity.isLinkSync(file.path) ||
          FileSystemEntity.isLinkSync(file.parent.path)) {
        return;
      }
      final now = DateTime.now();
      if (_lastCleanup == null ||
          now.difference(_lastCleanup!) >= const Duration(hours: 1)) {
        _cleanup(file, now);
      }
      final safeTag =
          RegExp(r'^[a-zA-Z0-9_-]{1,40}$').hasMatch(tag) ? tag : 'app';
      final safe = sanitize(
          message.length > 2048 ? message.substring(0, 2048) : message);
      final line = '[${now.toIso8601String()}] [$level] [$safeTag] $safe\n';
      if (file.existsSync() &&
          file.lengthSync() + utf8.encode(line).length > maxBytes) {
        for (int i = maxBackups - 1; i >= 0; i--) {
          final old = i == 0 ? file : File('${file.path}.$i');
          if (old.existsSync() && !FileSystemEntity.isLinkSync(old.path)) {
            old.renameSync('${file.path}.${i + 1}');
          }
        }
        _cleanup(file, now);
      }
      file.writeAsStringSync(line, mode: FileMode.append);
    } on FileSystemException {
      _failure();
    }
  }

  void debug(String tag, String message) => log(levelDebug, tag, message);
  void info(String tag, String message) => log(levelInfo, tag, message);
  void warn(String tag, String message) => log(levelWarn, tag, message);
  void error(String tag, String message) => log(levelError, tag, message);
  void fatal(String tag, String message) => log(levelFatal, tag, message);
  void exception(String tag, Object error, StackTrace? stackTrace) =>
      log(levelError, tag, '异常类型 ${error.runtimeType}');

  /// 只接受本版本定义的事件语法。旧格式、任意自由文本、堆栈一律排除。
  Future<List<Map<String, Object>>> recentEvents() async {
    final events = <Map<String, Object>>[];
    if (FileSystemEntity.isLinkSync(File(logPath).parent.path)) return events;
    final now = DateTime.now();
    for (int i = 0; i <= maxBackups && events.length < 50; i++) {
      final f = File(i == 0 ? logPath : '$logPath.$i');
      try {
        if (!f.existsSync() ||
            FileSystemEntity.isLinkSync(f.path) ||
            f.lengthSync() > maxBytes) {
          continue;
        }
        for (final line in (await f.readAsLines()).reversed) {
          final match = _event.firstMatch(line);
          if (match == null) continue;
          final time = DateTime.tryParse(match[1]!);
          if (time == null || now.difference(time) >= retention) continue;
          events.add({
            'time': time.toIso8601String(),
            'level': match[2]!,
            'id': match[3]!,
            'backend': match[4]!,
            'stage': match[5]!,
            'result': match[6]!,
            'elapsed_ms': int.parse(match[7]!),
            'stage_ms': int.parse(match[8]!)
          });
          if (events.length == 50) break;
        }
      } on FileSystemException {
        continue;
      } on FormatException {
        continue;
      }
    }
    return events.reversed.toList();
  }

  static final _event = RegExp(
      r'^\[([0-9T:.-]{19,26})\] \[(DEBUG|INFO|WARN|ERROR)\] \[Input\] id=([0-9]{1,20}) '
      r'backend=(none|fcitx5|gnome|portal|xtest|unicode|wtype|wayland-keyboard) '
      r'stage=(focus|route|prepare|authorize|clipboard|send|read|restore|finish) '
      r'result=(start|ok|missing|ambiguous|changed|blocked|unavailable|rejected|timeout|failed|submitted|manual|moved|cancelled|uncertain|protectedClipboard) '
      r'elapsed_ms=(\d{1,12}) stage_ms=(\d{1,12})$');

  Future<Map<String, Object>> report() async => {
        'schema': 1,
        'platform': Platform.operatingSystem,
        'dart': Platform.version.split(' ').first,
        'created': DateTime.now().toUtc().toIso8601String(),
        'level': threshold,
        'events': await recentEvents(),
      };

  Future<String> exportReport({Object? error}) async {
    final data = await report();
    if (error != null) {
      data['errorCategory'] = switch (error) {
        FileSystemException() => 'filesystem',
        SocketException() => 'socket',
        FormatException() => 'format',
        StateError() => 'state',
        ArgumentError() => 'argument',
        _ => 'other',
      };
    }
    return const JsonEncoder.withIndent('  ').convert(data);
  }

  static Future<String> saveReport(Map<String, Object?> data) async {
    final dir = File(logPath).parent;
    await _privateDir(dir);
    final tmp = await dir.createTemp('.export-');
    try {
      final file = File('${tmp.path}/report.json');
      await file.writeAsString(
          '${const JsonEncoder.withIndent('  ').convert(data)}\n',
          flush: true);
      final mode =
          await Process.run('/usr/bin/chmod', ['600', '--', file.path]);
      if (mode.exitCode != 0) throw FileSystemException();
      final output = await file.rename('${dir.path}/diagnostics.json');
      return output.path;
    } finally {
      await tmp.delete(recursive: true);
    }
  }
}
