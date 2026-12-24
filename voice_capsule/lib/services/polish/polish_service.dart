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
  /// 'rejected_too_short' |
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

  /// [onPartial] 给出当前阶段的累计文本。翻译开始时先用润色阶段报告最终的
  /// 润色结果，再用空文本报告翻译阶段，不等第一个译文字块。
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
    Duration stallTimeout = PolishService.stallTimeout,
    Duration perCharBudget = PolishService.perCharBudget,
  })  : _server = server,
        _client = PolishClient(server),
        _modelPath = modelPath,
        _timeout = timeout,
        _maxChars = maxChars,
        _translateTarget = translateTarget,
        _postProcessor = postProcessor,
        _stallTimeout = stallTimeout,
        _perCharBudget = perCharBudget;

  /// 开始出字后，超过这么久没有新内容就视为卡住
  static const Duration stallTimeout = Duration(seconds: 5);

  /// 每阶段硬上限中按输入字数追加的时间
  static const Duration perCharBudget = Duration(milliseconds: 100);

  final Duration _stallTimeout;
  final Duration _perCharBudget;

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

    // 超时与取消共用一个"中止"信号。超时按进度计算（见 _Watchdog）：
    // 第一阶段的首字预算从这里开始，包含 llama-server 冷启动
    final abort = Completer<String>();
    final timeout = _timeout();
    final watchdog = _Watchdog(abort)
      ..startStage(timeout, timeout + _perCharBudget * trimmed.length);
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
        watchdog: watchdog,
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

      // 翻译阶段重新给首字预算和硬上限（字数取润色结果的长度）
      watchdog.startStage(timeout, timeout + _perCharBudget * polished.length);
      // 先给出实际送去翻译的文本（经过后处理，可能与最后一次 partial 不同），
      // 再报告进入翻译；这两次不是模型出字，不碰计时
      if (!abort.isCompleted) {
        onPartial?.call(PolishStage.polishing, polished);
        onPartial?.call(PolishStage.translating, '');
      }
      final translatedRaw = await _stream(
        translateMessages(polished, _translateTarget()),
        maxTokens: min(1024, polished.length * 3 + 64),
        stage: PolishStage.translating,
        onPartial: onPartial,
        abort: abort,
        watchdog: watchdog,
      );
      if (translatedRaw.$2 != null) return fallback(translatedRaw.$2!);
      final rejectedT =
          _reject(polished, translatedRaw.$1!, isTranslation: true);
      if (rejectedT != null) return fallback(rejectedT);
      return PolishOutcome(text: translatedRaw.$1!.trim(), usedOriginal: false);
    } catch (_) {
      return fallback('error');
    } finally {
      watchdog.cancel();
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
      case PolishRejectReason.tooShort:
        return 'rejected_too_short';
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
    required _Watchdog watchdog,
  }) async {
    if (abort.isCompleted) return (null, await abort.future);
    final buf = StringBuffer();
    final done = Completer<String?>();
    final sub = _client.chatStream(messages, maxTokens: maxTokens).listen(
      (chunk) {
        if (abort.isCompleted || done.isCompleted) return;
        buf.write(chunk);
        watchdog.progress(_stallTimeout);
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

/// 按进度计算的超时，同一时刻只有一个计时器：
/// - 每个阶段开始时给 `timeout_seconds` 的首字预算（第一阶段还包含冷启动）；
/// - 开始出字后，每收到一块就把计时器重置为卡顿阈值（默认 5 秒）；
/// - 每个阶段另有硬上限：`timeout_seconds + 输入字数 × 0.1 秒`，从阶段开始计，
///   计时器到期时间不会超过它，避免模型不停输出拖住上屏。
/// 任一计时到期都以 'timeout' 完成中止信号，调用方据此上屏原文。
class _Watchdog {
  _Watchdog(this._abort);

  final Completer<String> _abort;
  final Stopwatch _clock = Stopwatch()..start();
  Timer? _timer;
  Duration _hardDeadline = Duration.zero;

  void startStage(Duration firstToken, Duration hardCap) {
    _hardDeadline = _clock.elapsed + hardCap;
    _arm(firstToken);
  }

  void progress(Duration stall) => _arm(stall);

  void _arm(Duration wait) {
    _timer?.cancel();
    final remaining = _hardDeadline - _clock.elapsed;
    final d = wait < remaining ? wait : remaining;
    _timer = Timer(d.isNegative ? Duration.zero : d, () {
      if (!_abort.isCompleted) _abort.complete('timeout');
    });
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
  }
}
