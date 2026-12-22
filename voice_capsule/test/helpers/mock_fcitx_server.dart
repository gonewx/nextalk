import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class MockFcitxServer {
  ServerSocket? _server;
  final List<Uint8List> receivedMessages = [];
  final List<String> decodedTexts = []; // 解码后的文本 (用于验证)
  final String socketPath;
  Socket? _lastClient;
  int? reply = 3;

  /// 依次用于接下来几条文字的回复，用完后用 [reply]
  final List<int> replies = [];

  /// 收到每条文字时调用，在回复之前
  void Function()? onMessage;

  /// 新插件支持扩展帧；旧插件把它当成超长消息，直接断开连接
  bool extended = false;

  /// 对“记住目标”的回复，null 表示不回复
  int? captureReply = 0x10;
  Duration? captureDelay;

  /// 收到的扩展帧的操作码，包括旧插件拒绝的
  final List<int> opcodes = [];
  int connections = 0;

  // [FIX-M3] TCP 分包缓冲区
  final List<int> _buffer = [];

  MockFcitxServer({String? path})
      : socketPath = path ??
            '/tmp/test-nextalk-${DateTime.now().millisecondsSinceEpoch}.sock';

  Future<void> start() async {
    // 清理旧 socket 文件
    final file = File(socketPath);
    if (await file.exists()) await file.delete();

    _server = await ServerSocket.bind(
      InternetAddress(socketPath, type: InternetAddressType.unix),
      0,
    );

    _server!.listen((client) {
      _lastClient = client;
      connections++;
      _buffer.clear(); // 上一个连接没有处理完的数据作废
      client.done.ignore();
      client.listen((data) {
        // [FIX-M3] 添加到缓冲区并尝试解析完整消息
        _buffer.addAll(data);
        _processBuffer(client);
      }, onError: (_) {});
    });
  }

  // [FIX-M3] 处理缓冲区中的完整消息
  void _processBuffer(Socket client) {
    while (_buffer.length >= 4) {
      // 读取消息长度
      final byteData =
          ByteData.sublistView(Uint8List.fromList(_buffer.sublist(0, 4)));
      final header = byteData.getUint32(0, Endian.little);
      final isExtended = header & 0x80000000 != 0;
      final length = header & 0x7fffffff;

      // 检查是否有完整消息
      if (_buffer.length < 4 + length) {
        break; // 等待更多数据
      }

      // 提取完整消息
      final messageBytes = Uint8List.fromList(_buffer.sublist(0, 4 + length));
      if (isExtended) {
        opcodes.add(messageBytes[4]);
        if (!extended) {
          _buffer.clear();
          client.destroy();
          return;
        }
        if (messageBytes[4] == 0x01) {
          final reply = captureReply;
          final delay = captureDelay;
          if (reply != null && delay == null) client.add([reply]);
          // 迟到时客户端可能已经断开
          if (reply != null && delay != null) {
            Timer(delay, () => client.add([reply]));
          }
          _buffer.removeRange(0, 4 + length);
          continue;
        }
      }
      receivedMessages.add(messageBytes);
      onMessage?.call();
      final answer = replies.isEmpty ? reply : replies.removeAt(0);
      if (answer != null) client.add([answer]);

      // 解码文本
      try {
        final text = utf8.decode(_buffer.sublist(isExtended ? 5 : 4, 4 + length));
        decodedTexts.add(text);
      } catch (e) {
        // UTF-8 解码失败，跳过
      }

      // 从缓冲区移除已处理的消息
      _buffer.removeRange(0, 4 + length);
    }
  }

  /// 获取最后一条解码的消息文本
  String? get lastDecodedText =>
      decodedTexts.isNotEmpty ? decodedTexts.last : null;

  /// 验证最后一条消息是否与预期匹配
  bool verifyLastMessage(String expected) {
    return lastDecodedText == expected;
  }

  /// 验证协议格式是否正确 (用于测试协议编码)
  bool verifyProtocolFormat(Uint8List data) {
    if (data.length < 4) return false;
    final byteData = ByteData.sublistView(data);
    final declaredLength = byteData.getUint32(0, Endian.little);
    return data.length == 4 + declaredLength;
  }

  /// 自行决定何时回复 ([reply] 为 null 时使用)
  void send(int byte) => _lastClient?.add([byte]);

  /// 模拟服务端关闭连接
  Future<void> disconnectClient() async {
    await _lastClient?.close();
    _lastClient = null;
  }

  Future<void> stop() async {
    await _lastClient?.close();
    await _server?.close();
    final file = File(socketPath);
    if (await file.exists()) await file.delete();
  }

  void clear() {
    receivedMessages.clear();
    decodedTexts.clear();
    _buffer.clear(); // [FIX-M3] 清理缓冲区
  }
}
