/// 本地大模型润色/翻译使用的 GGUF 模型。
enum PolishModel {
  qwen35_2b(
    fileName: 'Qwen3.5-2B-Q4_K_M.gguf',
    url: 'https://hf-mirror.com/unsloth/Qwen3.5-2B-GGUF/resolve/main/'
        'Qwen3.5-2B-Q4_K_M.gguf',
    sha256: 'aaf42c8b7c3cab2bf3d69c355048d4a0ee9973d48f16c731c0520ee914699223',
    sizeBytes: 1280835840,
    displayName: 'Qwen3.5-2B Q4_K_M',
  ),
  qwen35_0_8b(
    fileName: 'Qwen3.5-0.8B-Q4_K_M.gguf',
    url: 'https://hf-mirror.com/unsloth/Qwen3.5-0.8B-GGUF/resolve/main/'
        'Qwen3.5-0.8B-Q4_K_M.gguf',
    sha256: 'bd258782e35f7f458f8aced1adc053e6e92e89bc735ba3be89d38a06121dc517',
    sizeBytes: 532517120,
    displayName: 'Qwen3.5-0.8B Q4_K_M',
  );

  const PolishModel({
    required this.fileName,
    required this.url,
    required this.sha256,
    required this.sizeBytes,
    required this.displayName,
  });

  final String fileName;
  final String url;
  final String sha256;
  final int sizeBytes;
  final String displayName;

  /// `'0.8b'` 对应 0.8B，其余取值（含 null）使用默认的 2B。
  static PolishModel fromConfig(String? value) =>
      value?.trim().toLowerCase() == '0.8b' ? qwen35_0_8b : qwen35_2b;
}
