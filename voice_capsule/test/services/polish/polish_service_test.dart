import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/polish/llama_server_process.dart';
import 'package:voice_capsule/services/polish/polish_service.dart';
import 'package:voice_capsule/services/text_post_processor.dart';

/// 假子进程：kill 后立即"退出"
class FakeProcess implements Process {
  final Completer<int> _exit = Completer<int>();

  @override
  int get pid => 2147483646;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  late final IOSink stdin =
      IOSink(StreamController<List<int>>(sync: true)..stream.listen((_) {}));

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exit.isCompleted) _exit.complete(-15);
    return true;
  }
}

/// 一次 chat 请求的预设响应：依次发送 chunks；hang 为 true 时发完不结束；
/// tail 不为 null 时用它代替结尾的 `data: [DONE]`；gaps[i] 为发送第 i 块前的等待
class Reply {
  final List<String> chunks;
  final bool hang;
  final String? tail;
  final List<Duration>? gaps;
  Reply(this.chunks, {this.hang = false, this.tail, this.gaps});
}

void main() {
  late Directory dir;
  late String sock;
  late List<HttpServer> servers;
  late List<Map<String, dynamic>> bodies;
  late List<Reply> replies;
  late int starts;
  LlamaServerProcess? server;

  String sse(String content) => 'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': content}
              }
            ]
          })}\n\n';

  Future<void> handleChat(HttpRequest req) async {
    final body = await utf8.decoder.bind(req).join();
    bodies.add(jsonDecode(body) as Map<String, dynamic>);
    final reply = replies.removeAt(0);
    req.response.headers.contentType =
        ContentType('text', 'event-stream', charset: 'utf-8');
    req.response.bufferOutput = false;
    for (var i = 0; i < reply.chunks.length; i++) {
      final c = reply.chunks[i];
      final gap = reply.gaps != null && i < reply.gaps!.length
          ? reply.gaps![i]
          : Duration.zero;
      if (gap > Duration.zero) await Future<void>.delayed(gap);
      req.response.write(sse(c));
      await req.response.flush();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    if (reply.hang) return;
    req.response.write(reply.tail ?? 'data: [DONE]\n\n');
    await req.response.close();
  }

  Future<Process> starter(String exe, List<String> args,
      {Map<String, String>? environment}) async {
    starts++;
    final s = await HttpServer.bind(
        InternetAddress(sock, type: InternetAddressType.unix), 0);
    servers.add(s);
    s.listen((req) {
      if (req.uri.path == '/health') {
        req.response.write('{"status":"ok"}');
        req.response.close();
      } else if (req.uri.path == '/v1/chat/completions') {
        unawaited(handleChat(req).catchError((_) {}));
      } else {
        req.response.statusCode = 404;
        req.response.close();
      }
    });
    return FakeProcess();
  }

  PolishService make({
    String? Function()? modelPath,
    Duration timeout = const Duration(seconds: 5),
    Duration stall = PolishService.stallTimeout,
    Duration perChar = PolishService.perCharBudget,
    TextPostProcessor processor = const TextPostProcessor(),
  }) {
    final mp = modelPath ?? () => '/models/m.gguf';
    server = LlamaServerProcess(
      binaryPath: '/opt/nx/lib/llama/llama-server',
      modelPath: mp,
      threads: 4,
      idleExit: const Duration(minutes: 10),
      socketPath: sock,
      pidFilePath: '${dir.path}/s.pid',
      starter: starter,
      readyTimeout: const Duration(seconds: 5),
    );
    return PolishService(
      server: server!,
      modelPath: mp,
      timeout: () => timeout,
      maxChars: () => 500,
      translateTarget: () => 'English',
      postProcessor: () => processor,
      stallTimeout: stall,
      perCharBudget: perChar,
    );
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('nx_polish_');
    sock = '${dir.path}/s.sock';
    servers = [];
    bodies = [];
    replies = [];
    starts = 0;
    server = null;
  });

  tearDown(() async {
    await server?.stop();
    for (final s in servers) {
      await s.close(force: true);
    }
    await dir.delete(recursive: true);
  });

  test('streams partials and returns polished', () async {
    replies.add(Reply(['我们', '四点开会。']));
    final partials = <String>[];
    final out = await make().run('嗯我们四点开会', SubmitMode.polish,
        onPartial: (stage, p) {
      expect(stage, PolishStage.polishing);
      partials.add(p);
    });
    expect(partials, ['我们', '我们四点开会。']);
    expect(out.text, '我们四点开会。');
    expect(out.usedOriginal, isFalse);
  });

  test('request body', () async {
    replies.add(Reply(['四点开会。']));
    await make().run('四点开会', SubmitMode.polish);
    final body = bodies.single;
    expect(body['stream'], true);
    expect(body['temperature'], 0);
    expect(body['chat_template_kwargs']['enable_thinking'], false);
    expect((body['messages'] as List).length, 16);
  });

  test('translate uses polished text', () async {
    replies.add(Reply(['四点开会。']));
    replies.add(Reply(['Meeting at 4.']));
    final reports = <(PolishStage, String)>[];
    final out = await make().run('嗯四点开会', SubmitMode.translate,
        onPartial: (stage, p) => reports.add((stage, p)));
    expect(bodies.length, 2);
    final msgs = (bodies[1]['messages'] as List).cast<Map>();
    final lastUser = msgs.lastWhere((m) => m['role'] == 'user');
    expect(lastUser['content'], endsWith('<原文>四点开会。</原文>'));
    expect(out.text, 'Meeting at 4.');
    expect(out.usedOriginal, isFalse);
    expect(reports, [
      (PolishStage.polishing, '四点开会。'),
      (PolishStage.polishing, '四点开会。'),
      (PolishStage.translating, ''),
      (PolishStage.translating, 'Meeting at 4.'),
    ]);
  });

  test('翻译一开始就报告阶段，并先给出实际送去翻译的润色结果', () async {
    replies.add(Reply(['把杰森', '发给我。 ']));
    replies.add(Reply([], hang: true));
    final reports = <(PolishStage, String)>[];
    final translating = Completer<void>();
    final cancel = PolishCancel();
    final running = make(
            processor: const TextPostProcessor(replacements: {'杰森': 'JSON'}))
        .run('嗯把杰森发给我', SubmitMode.translate, cancel: cancel,
            onPartial: (stage, p) {
      reports.add((stage, p));
      if (stage == PolishStage.translating) translating.complete();
    });
    // 模型还没有输出任何译文
    await translating.future.timeout(const Duration(seconds: 3));
    while (bodies.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final request =
        (bodies[1]['messages'] as List).cast<Map>().last['content'] as String;
    final sent = RegExp('<原文>(.*)</原文>').firstMatch(request)![1]!;
    expect(sent, contains('JSON'));
    expect(reports.skip(reports.length - 2), [
      (PolishStage.polishing, sent),
      (PolishStage.translating, ''),
    ]);
    cancel.cancel();
    final out = await running;
    expect(out.reason, 'cancelled');
    expect(out.text, '嗯把杰森发给我');
  });

  test('提前报告翻译阶段不算出字，首字超时照常触发', () async {
    replies.add(Reply(['四点开会。']));
    replies.add(Reply([], hang: true));
    final stages = <PolishStage>[];
    final sinceReport = Stopwatch();
    // 卡顿阈值远小于首字预算：若提前报告被当成出字，100ms 就会超时
    final out = await make(
            timeout: const Duration(milliseconds: 600),
            stall: const Duration(milliseconds: 100),
            perChar: const Duration(seconds: 1))
        .run('嗯四点开会', SubmitMode.translate, onPartial: (stage, _) {
      stages.add(stage);
      if (stage == PolishStage.translating) sinceReport.start();
    });
    expect(stages.last, PolishStage.translating);
    expect(out.reason, 'timeout');
    expect(out.text, '嗯四点开会');
    expect(out.usedOriginal, isTrue);
    expect(sinceReport.elapsedMilliseconds, inInclusiveRange(500, 3000));
  });

  test('timeout returns original', () async {
    replies.add(Reply(['我们'], hang: true));
    final out = await make(timeout: const Duration(milliseconds: 300))
        .run('嗯我们四点开会', SubmitMode.polish);
    expect(out.reason, 'timeout');
    expect(out.text, '嗯我们四点开会');
    expect(out.usedOriginal, isTrue);
  });

  test('slow but steady stream finishing after timeout succeeds', () async {
    const gap = Duration(milliseconds: 200);
    replies.add(Reply(['我', '们', '四', '点', '开', '会。'],
        gaps: List.filled(6, gap)));
    final sw = Stopwatch()..start();
    final out = await make(
            timeout: const Duration(milliseconds: 600),
            stall: const Duration(milliseconds: 800),
            perChar: const Duration(milliseconds: 300))
        .run('嗯我们四点开会', SubmitMode.polish);
    expect(sw.elapsedMilliseconds, greaterThan(600));
    expect(out.usedOriginal, isFalse, reason: '${out.reason}');
    expect(out.text, '我们四点开会。');
  });

  test('stall mid-stream returns original with timeout', () async {
    replies.add(Reply(['我们'], hang: true));
    final sw = Stopwatch()..start();
    final out = await make(
            timeout: const Duration(seconds: 2),
            stall: const Duration(milliseconds: 200),
            perChar: const Duration(milliseconds: 500))
        .run('嗯我们四点开会', SubmitMode.polish);
    expect(out.reason, 'timeout');
    expect(out.text, '嗯我们四点开会');
    expect(out.usedOriginal, isTrue);
    expect(sw.elapsedMilliseconds, lessThan(1500));
  });

  test('no first token within timeout returns original', () async {
    replies.add(Reply([], hang: true));
    final sw = Stopwatch()..start();
    final out = await make(
            timeout: const Duration(milliseconds: 300),
            stall: const Duration(seconds: 5),
            perChar: const Duration(seconds: 1))
        .run('嗯我们四点开会', SubmitMode.polish);
    expect(out.reason, 'timeout');
    expect(out.text, '嗯我们四点开会');
    expect(out.usedOriginal, isTrue);
    expect(sw.elapsedMilliseconds, lessThan(2000));
  });

  test('steady stream beyond the hard cap returns original', () async {
    replies.add(Reply(List.filled(20, '我'),
        gaps: List.filled(20, const Duration(milliseconds: 50))));
    final out = await make(
            timeout: const Duration(milliseconds: 200),
            stall: const Duration(milliseconds: 300),
            perChar: const Duration(milliseconds: 10))
        .run('嗯我们四点开会', SubmitMode.polish);
    expect(out.reason, 'timeout');
    expect(out.text, '嗯我们四点开会');
  });

  test('translate stage gets its own first-token budget', () async {
    const gap = Duration(milliseconds: 400);
    replies.add(Reply(['四点', '开会。'], gaps: [gap, gap]));
    replies.add(Reply(['Meeting at 4.'], gaps: [gap]));
    final out = await make(
            timeout: const Duration(milliseconds: 700),
            stall: const Duration(milliseconds: 800),
            perChar: const Duration(milliseconds: 100))
        .run('嗯四点开会', SubmitMode.translate);
    expect(out.usedOriginal, isFalse, reason: '${out.reason}');
    expect(out.text, 'Meeting at 4.');
  });

  test('cancel mid-stream returns original', () async {
    replies.add(Reply(['我们'], hang: true));
    final cancel = PolishCancel();
    final out = await make().run('嗯我们四点开会', SubmitMode.polish,
        onPartial: (_, __) => cancel.cancel(), cancel: cancel);
    expect(out.reason, 'cancelled');
    expect(out.text, '嗯我们四点开会');
    expect(out.usedOriginal, isTrue);
  });

  test('model missing returns original', () async {
    final out =
        await make(modelPath: () => null).run('四点开会', SubmitMode.polish);
    expect(out.reason, 'model_missing');
    expect(out.text, '四点开会');
    expect(out.usedOriginal, isTrue);
    expect(starts, 0);
    expect(bodies, isEmpty);
  });

  test('rejected too long', () async {
    final original = '我们明天下午四点在三楼会议室开会讨论发布计划' * 2;
    expect(original.length, greaterThanOrEqualTo(40));
    replies.add(Reply([original * 3]));
    final out = await make().run(original, SubmitMode.polish);
    expect(out.reason, 'rejected_too_long');
    expect(out.text, original);
    expect(out.usedOriginal, isTrue);
  });

  test('replacement dictionary applied after polish', () async {
    replies.add(Reply(['把杰森发给我。']));
    final out = await make(
            processor: const TextPostProcessor(replacements: {'杰森': 'JSON'}))
        .run('嗯把杰森发给我', SubmitMode.polish);
    expect(out.text, contains('JSON'));
    expect(out.usedOriginal, isFalse);
  });

  test('post-polish keeps acronym case', () async {
    replies.add(Reply(['提交 PR，然后跑 CI。']));
    final out = await make().run('嗯提交 PR 然后跑 CI', SubmitMode.polish);
    expect(out.text, contains('PR'));
    expect(out.text, contains('CI'));
    expect(out.usedOriginal, isFalse);
  });

  test('error event mid-stream returns original', () async {
    replies.add(Reply(['我们'],
        tail: 'data: ${jsonEncode({
          'error': {'code': 500, 'message': 'boom', 'type': 'server_error'}
        })}\n\n'));
    final out = await make().run('嗯我们四点开会', SubmitMode.polish);
    expect(out.reason, 'error');
    expect(out.text, '嗯我们四点开会');
    expect(out.usedOriginal, isTrue);
  });

  test('stream ending without DONE returns original', () async {
    replies.add(Reply(['我们'], tail: ''));
    final out = await make().run('嗯我们四点开会', SubmitMode.polish);
    expect(out.reason, 'error');
    expect(out.text, '嗯我们四点开会');
    expect(out.usedOriginal, isTrue);
  });

  test('finish_reason length returns original', () async {
    replies.add(Reply(['我们'],
        tail: 'data: ${jsonEncode({
          'choices': [
            {'delta': {}, 'finish_reason': 'length'}
          ]
        })}\n\ndata: [DONE]\n\n'));
    final out = await make().run('嗯我们四点开会', SubmitMode.polish);
    expect(out.reason, 'error');
    expect(out.text, '嗯我们四点开会');
    expect(out.usedOriginal, isTrue);
  });

  test('finish_reason stop without DONE succeeds', () async {
    replies.add(Reply(['我们四点开会。'],
        tail: 'data: ${jsonEncode({
          'choices': [
            {'delta': {}, 'finish_reason': 'stop'}
          ]
        })}\n\n'));
    final out = await make().run('嗯我们四点开会', SubmitMode.polish);
    expect(out.text, '我们四点开会。');
    expect(out.usedOriginal, isFalse);
  });
}
