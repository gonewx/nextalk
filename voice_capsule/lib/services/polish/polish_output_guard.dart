/// 润色/翻译输出被拒绝的原因
enum PolishRejectReason { empty, tooLong, tooShort, protocol }

/// 一段话的大致分量：中日韩文字一个字算 1，其他文字四个字母算 1
double _weight(String text) => text.runes
    .fold(0, (sum, rune) => sum + (rune >= 0x2E80 ? 1 : 0.25));

/// 校验模型输出；返回 null 表示通过，否则返回拒绝原因（调用方应上屏原文）
PolishRejectReason? checkPolishOutput(
  String input,
  String output, {
  required bool isTranslation,
}) {
  if (output.trim().isEmpty) return PolishRejectReason.empty;
  for (final tag in const ['<think>', '</think>', '<原文>', '</原文>']) {
    if (output.contains(tag) && !input.contains(tag)) {
      return PolishRejectReason.protocol;
    }
  }
  final limit = isTranslation ? input.length * 8 + 40 : input.length * 1.5 + 20;
  if (output.length > limit) return PolishRejectReason.tooLong;
  // 八种目标语言的正常译文，长句的分量都在原文的 0.7 倍以上；短句相差大，不判断
  final weight = isTranslation ? _weight(input) : 0;
  if (weight >= 20 && _weight(output) < weight * 0.3) {
    return PolishRejectReason.tooShort;
  }
  return null;
}
