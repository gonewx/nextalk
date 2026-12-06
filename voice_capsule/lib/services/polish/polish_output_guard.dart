/// 润色/翻译输出被拒绝的原因
enum PolishRejectReason { empty, tooLong, protocol }

/// 校验模型输出；返回 null 表示通过，否则返回拒绝原因（调用方应上屏原文）
PolishRejectReason? checkPolishOutput(
  String input,
  String output, {
  required bool isTranslation,
}) {
  if (output.trim().isEmpty) return PolishRejectReason.empty;
  if (output.contains('<think>') || output.contains('</think>')) {
    return PolishRejectReason.protocol;
  }
  final limit = isTranslation ? input.length * 4 + 40 : input.length * 1.5 + 20;
  if (output.length > limit) return PolishRejectReason.tooLong;
  return null;
}
