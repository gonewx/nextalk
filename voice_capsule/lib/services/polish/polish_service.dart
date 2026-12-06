import 'dart:async';
import 'dart:math';

import '../text_post_processor.dart';
import 'llama_server_process.dart';
import 'polish_client.dart';
import 'polish_output_guard.dart';
import 'polish_prompts.dart';

/// 提交方式：普通上屏、润色后上屏、润色并翻译后上屏
enum SubmitMode { plain, polish, translate }

/// 润色流程当前所处阶段
enum PolishStage { polishing, translating }

/// 润色结果；usedOriginal 为 true 时 text 是原文，reason 说明原因
class PolishOutcome {
  const PolishOutcome({
    required this.text,
    required this.usedOriginal,
    this.reason,
  });

  final String text;
  final bool usedOriginal;

  /// 'empty_input' | 'too_long_input' | 'model_missing' | 'start_failed' |
  /// 'timeout' | 'cancelled' | 'rejected_empty' | 'rejected_too_long' |
  /// 'rejected_protocol' | 'error'
  final String? reason;
}

/// 润色取消令牌
class PolishCancel {
  final Completer<void> _completer = Completer<void>();

  void cancel() {
    if (!_completer.isCompleted) _completer.complete();
  }

  bool get isCancelled => _completer.isCompleted;

  Future<void> get whenCancelled => _completer.future;
}

/// 润色器接口（便于调用方注入假实现）
abstract class Polisher {
  bool get modelReady;

  Future<void> prewarm();

  Future<PolishOutcome> run(
    String original,
    SubmitMode mode, {
    void Function(PolishStage stage, String partial)? onPartial,
    PolishCancel? cancel,
  });
}

/// 基于本地 llama-server 的润色/翻译服务。任何失败都返回原文。
class PolishService implements Polisher {
  PolishService({
    required LlamaServerProcess server,
    required String? Function() modelPath,
    required Duration Function() timeout,
    required int Function() maxChars,
    required String Function() translateTarget,
    required TextPostProcessor Function() postProcessor,
  })  : _server = server,
        _client = PolishClient(server),
        _modelPath = modelPath,
        _timeout = timeout,
        _maxChars = maxChars,
        _translateTarget = translateTarget,
        _postProcessor = postProcessor;

  final LlamaServerProcess _server;
  final PolishClient _client;
  final String? Function() _modelPath;
  final Duration Function() _timeout;
  final int Function() _maxChars;
  final String Function() _translateTarget;
  final TextPostProcessor Function() _postProcessor;

  @override
  bool get modelReady => _modelPath() != null;

  @override
  Future<void> prewarm() async {
    if (!modelReady) return;
    try {
      await _server.ensureRunning();
    } catch (_) {}
  }

  @override
  Future<PolishOutcome> run(
    String original,
    SubmitMode mode, {
    void Function(PolishStage stage, String partial)? onPartial,
    PolishCancel? cancel,
  }) async {
    if (mode == SubmitMode.plain) {
      return PolishOutcome(text: original, usedOriginal: false);
    }
    PolishOutcome fallback(String reason) =>
        PolishOutcome(text: original, usedOriginal: true, reason: reason);

    final trimmed = original.trim();
    if (trimmed.isEmpty) return fallback('empty_input');
    if (trimmed.length > _maxChars()) return fallback('too_long_input');
    if (_modelPath() == null) return fallback('model_missing');

    // 超时与取消共用一个"中止"信号，整个 run（含启动和两步请求）共用一个超时
    final abort = Completer<String>();
    final timer = Timer(_timeout(), () {
      if (!abort.isCompleted) abort.complete('timeout');
    });
    if (cancel != null) {
      unawaited(cancel.whenCancelled.then((_) {
        if (!abort.isCompleted) abort.complete('cancelled');
      }));
    }

    try {
      try {
        final r = await Future.any<String?>(
            [_server.ensureRunning().then((_) => null), abort.future]);
        if (r != null) return fallback(r);
      } catch (_) {
        return fallback('start_failed');
      }

      final polishedRaw = await _stream(
        polishMessages(trimmed),
        maxTokens: min(1024, original.length * 3 + 64),
        stage: PolishStage.polishing,
        onPartial: onPartial,
        abort: abort,
      );
      if (polishedRaw.$2 != null) return fallback(polishedRaw.$2!);
      final rejected =
          _reject(trimmed, polishedRaw.$1!, isTranslation: false);
      if (rejected != null) return fallback(rejected);
      final polished = _postProcessor()
          .forPolishOutput()
          .process(polishedRaw.$1!.trim());
      if (polished.trim().isEmpty) return fallback('rejected_empty');

      if (mode == SubmitMode.polish) {
        return PolishOutcome(text: polished, usedOriginal: false);
      }

      final translatedRaw = await _stream(
        translateMessages(polished, _translateTarget()),
        maxTokens: min(1024, polished.length * 3 + 64),
        stage: PolishStage.translating,
        onPartial: onPartial,
        abort: abort,
      );
      if (translatedRaw.$2 != null) return fallback(translatedRaw.$2!);
      final rejectedT =
          _reject(polished, translatedRaw.$1!, isTranslation: true);
      if (rejectedT != null) return fallback(rejectedT);
      return PolishOutcome(text: translatedRaw.$1!.trim(), usedOriginal: false);
    } catch (_) {
      return fallback('error');
    } finally {
      timer.cancel();
    }
  }

  static String? _reject(String input, String output,
      {required bool isTranslation}) {
    switch (checkPolishOutput(input, output, isTranslation: isTranslation)) {
      case null:
        return null;
      case PolishRejectReason.empty:
        return 'rejected_empty';
      case PolishRejectReason.tooLong:
        return 'rejected_too_long';
      case PolishRejectReason.protocol:
        return 'rejected_protocol';
    }
  }

  /// 跑一次流式请求；返回 (累计文本, null) 或 (null, 失败原因)
  Future<(String?, String?)> _stream(
    List<Map<String, String>> messages, {
    required int maxTokens,
    required PolishStage stage,
    required void Function(PolishStage stage, String partial)? onPartial,
    required Completer<String> abort,
  }) async {
    if (abort.isCompleted) return (null, await abort.future);
    final buf = StringBuffer();
    final done = Completer<String?>();
    final sub = _client.chatStream(messages, maxTokens: maxTokens).listen(
      (chunk) {
        if (abort.isCompleted || done.isCompleted) return;
        buf.write(chunk);
        onPartial?.call(stage, buf.toString());
      },
      onError: (Object _) {
        if (!done.isCompleted) done.complete('error');
      },
      onDone: () {
        if (!done.isCompleted) done.complete(null);
      },
      cancelOnError: true,
    );
    final r = await Future.any<String?>([done.future, abort.future]);
    if (r != null) {
      await sub.cancel();
      return (null, r);
    }
    return (buf.toString(), null);
  }
}
