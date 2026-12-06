import 'dart:convert';
import 'dart:io';

import 'package:voice_capsule/constants/polish_constants.dart';
import 'package:voice_capsule/services/polish/llama_server_process.dart';
import 'package:voice_capsule/services/polish/polish_service.dart';
import 'package:voice_capsule/services/text_post_processor.dart';

/// 润色/翻译人工评测：逐条运行 test/fixtures/polish_eval_cases.json。
/// 用法：dart run tool/polish_eval.dart [--model <gguf>] [--threads N]
/// llama-server 路径取 NEXTALK_LLAMA_SERVER。只用于人工评测，不进 CI。
///
/// SettingsService / ModelManager 依赖 Flutter，无法在 dart run 中使用，
/// 这里按相同规则推出默认值。
Future<void> main(List<String> args) async {
  String? model;
  var threads = (Platform.numberOfProcessors ~/ 2).clamp(2, 8);
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--model' && i + 1 < args.length) {
      model = args[++i];
    } else if (args[i] == '--threads' && i + 1 < args.length) {
      threads = int.parse(args[++i]);
    } else {
      stderr.writeln(
          '用法：dart run tool/polish_eval.dart [--model <gguf>] [--threads N]');
      exitCode = 64;
      return;
    }
  }
  model ??= _defaultModelPath();
  if (!File(model).existsSync()) {
    stderr.writeln('模型文件不存在：$model');
    exitCode = 1;
    return;
  }
  final binary = LlamaServerProcess.defaultBinaryPath();
  if (!File(binary).existsSync()) {
    stderr.writeln('llama-server 不存在：$binary（用 NEXTALK_LLAMA_SERVER 指定）');
    exitCode = 1;
    return;
  }

  final cases = (jsonDecode(
          File('test/fixtures/polish_eval_cases.json').readAsStringSync())
      as List)
      .cast<Map<String, dynamic>>();

  // 独立的 socket / pid 文件，避免与正在运行的 Nextalk 冲突
  final tmp = Directory.systemTemp.createTempSync('nextalk_polish_eval_');
  final modelPath = model;
  final server = LlamaServerProcess(
    binaryPath: binary,
    modelPath: () => modelPath,
    threads: threads,
    idleExit: const Duration(minutes: 10),
    socketPath: '${tmp.path}/llm.sock',
    pidFilePath: '${tmp.path}/llm.pid',
    readyTimeout: const Duration(seconds: 120),
  );
  var target = 'English';
  final service = PolishService(
    server: server,
    modelPath: () => modelPath,
    timeout: () => const Duration(seconds: 60),
    maxChars: () => 500,
    translateTarget: () => target,
    postProcessor: () => const TextPostProcessor(),
  );

  stdout.writeln('模型：$model');
  stdout.writeln('线程：$threads');
  var passed = 0;
  try {
    final sw = Stopwatch()..start();
    await server.ensureRunning();
    stdout.writeln('启动耗时：${sw.elapsedMilliseconds} ms\n');

    for (final c in cases) {
      final name = c['name'] as String;
      final input = c['input'] as String;
      final caseTarget = c['target'] as String?;
      target = caseTarget ?? 'English';
      final mode = caseTarget == null ? SubmitMode.polish : SubmitMode.translate;
      final contains = (c['expect_contains'] as List? ?? []).cast<String>();
      final absent = (c['expect_absent'] as List? ?? []).cast<String>();

      final watch = Stopwatch()..start();
      int? firstMs;
      final out = await service.run(input, mode, onPartial: (_, __) {
        firstMs ??= watch.elapsedMilliseconds;
      });
      final ms = watch.elapsedMilliseconds;

      final lower = out.text.toLowerCase();
      final missing =
          contains.where((s) => !lower.contains(s.toLowerCase())).toList();
      final present =
          absent.where((s) => lower.contains(s.toLowerCase())).toList();
      final ok = !out.usedOriginal && missing.isEmpty && present.isEmpty;
      if (ok) passed++;

      stdout.writeln('[${ok ? 'PASS' : 'FAIL'}] $name'
          '${caseTarget == null ? '' : '（→$caseTarget）'}'
          '  ${ms}ms（首段 ${firstMs ?? '-'}ms）');
      stdout.writeln('  输入：$input');
      stdout.writeln('  输出：${out.text}');
      if (out.usedOriginal) stdout.writeln('  回退原文：${out.reason}');
      if (missing.isNotEmpty) stdout.writeln('  缺少：${missing.join('、')}');
      if (present.isNotEmpty) stdout.writeln('  不应出现：${present.join('、')}');
      stdout.writeln();
    }
  } finally {
    await server.stop();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  }
  stdout.writeln('通过：$passed / ${cases.length}');
}

String _defaultModelPath() {
  final env = Platform.environment;
  final xdg = env['XDG_DATA_HOME'];
  final dataHome =
      xdg != null && xdg.isNotEmpty ? xdg : '${env['HOME']}/.local/share';
  return '$dataHome/nextalk/models/polish/${PolishModel.qwen35_2b.fileName}';
}
