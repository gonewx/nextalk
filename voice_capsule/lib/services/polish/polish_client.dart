import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'llama_server_process.dart';

/// llama-server 的流式 chat 客户端（经 Unix socket）
class PolishClient {
  PolishClient(this._server);

  final LlamaServerProcess _server;

  /// POST /v1/chat/completions，逐段产出 choices[0].delta.content。
  /// 取消订阅时强制关闭 HttpClient。
  Stream<String> chatStream(List<Map<String, String>> messages,
      {required int maxTokens}) {
    late final StreamController<String> controller;
    HttpClient? client;
    var cancelled = false;

    void closeClient() {
      client?.close(force: true);
      client = null;
    }

    Future<void> run() async {
      _server.touch();
      try {
        final c = client = _server.createClient();
        final req = await c
            .postUrl(Uri.parse('http://localhost/v1/chat/completions'));
        req.headers.contentType = ContentType.json;
        req.add(utf8.encode(jsonEncode({
          'messages': messages,
          'stream': true,
          'temperature': 0,
          'max_tokens': maxTokens,
          'chat_template_kwargs': {'enable_thinking': false},
        })));
        final resp = await req.close();
        if (resp.statusCode != 200) {
          final body = await resp.transform(utf8.decoder).join();
          throw HttpException('llama-server ${resp.statusCode}: $body');
        }
        // 只有收到 [DONE] 或 finish_reason == 'stop' 才算完成；
        // 中途出错时 llama-server 发 error 事件后直接结束流，不发 [DONE]
        var completed = false;
        await for (final line in resp
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
          if (cancelled) break;
          final t = line.trim();
          if (!t.startsWith('data:')) continue;
          final data = t.substring(5).trim();
          if (data == '[DONE]') {
            completed = true;
            break;
          }
          final json = jsonDecode(data);
          if (json is! Map) continue;
          if (json['error'] != null) {
            throw HttpException('llama-server error: ${json['error']}');
          }
          final choices = json['choices'];
          if (choices is! List || choices.isEmpty) continue;
          final first = choices.first;
          final delta = first is Map ? first['delta'] : null;
          final content = delta is Map ? delta['content'] : null;
          if (content is String && content.isNotEmpty) controller.add(content);
          final finish = first is Map ? first['finish_reason'] : null;
          if (finish == 'stop') {
            completed = true;
          } else if (finish != null) {
            throw HttpException('llama-server finish_reason: $finish');
          }
        }
        if (!cancelled && !completed) {
          throw const HttpException('stream ended without [DONE]');
        }
      } catch (e, st) {
        if (!cancelled) controller.addError(e, st);
      } finally {
        closeClient();
        _server.touch();
        if (!cancelled) await controller.close();
      }
    }

    controller = StreamController<String>(
      onListen: () => unawaited(run()),
      onCancel: () {
        cancelled = true;
        closeClient();
      },
    );
    return controller.stream;
  }
}
