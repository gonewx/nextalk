import '../services/fcitx_client.dart';
import '../services/language_service.dart';
import '../services/polish/polish_service.dart';

/// 胶囊状态枚举
/// Story 3-3: 状态机与动画系统
/// Story 3-7: 新增初始化状态
/// SCP-002: 新增剪贴板复制状态
enum CapsuleState {
  /// 空闲/隐藏状态 - 窗口不可见
  idle,

  /// 聆听中 - 正在录音，等待用户说话
  /// 视觉: 红色圆点 + 向外光波，出现文字后展开成卡片
  listening,

  /// 麦克风预热中 - 录音流已打开，但麦克风刚从挂起恢复，输出尚不稳定
  /// 视觉: 较小的灰色圆点 + 向内弧线，稳定后点亮为 listening
  warmingUp,

  /// 处理中 - 录音已停止，正在收尾识别或提交文本
  /// 视觉: 暗红圆点，没有光波，保留已识别的文字
  processing,

  /// 错误状态 - 包含子类型
  /// 视觉: 卡片，黄色(警告)/灰色(无设备)圆点 + 错误文字 + 操作按钮
  error,

  /// 初始化中 - 首次运行检测
  /// Story 3-7: 新增
  initializing,

  /// 模型下载中
  /// Story 3-7: 新增
  downloading,

  /// 模型解压中
  /// Story 3-7: 新增
  extracting,

  /// SCP-002: 已复制到剪贴板
  /// 视觉: 卡片，绿色圆点 + "已复制到剪贴板，请粘贴"
  copiedToClipboard,

  /// 润色/翻译中 - 显示原话、润色结果和模型逐步生成的结果
  /// 视觉: 卡片，蓝紫(润色)/青色(翻译)圆点 + 已完成的行 + 正在生成的行
  polishing,
}

/// 错误子类型
/// Story 3-7: 细化错误类型
enum CapsuleErrorType {
  // === 音频相关 (细化) ===

  /// 未检测到麦克风
  audioNoDevice,

  /// 设备被占用
  audioDeviceBusy,

  /// 权限不足
  audioPermissionDenied,

  /// 运行时设备丢失
  audioDeviceLost,

  /// 初始化失败 (通用)
  audioInitFailed,

  // === 模型相关 (细化) ===

  /// 模型未找到
  modelNotFound,

  /// 模型不完整
  modelIncomplete,

  /// 模型损坏
  modelCorrupted,

  /// 加载失败
  modelLoadFailed,

  // === 连接相关 ===

  /// Socket/Fcitx5 错误 (使用 fcitxError 字段细化)
  socketError,

  // === 其他 ===

  /// 文字已经交出，但可能不完整。只是提示，没有任何操作
  textIncomplete,

  /// 未知错误
  unknown,
}

/// 状态数据封装
/// [Source: docs/front-end-spec.md#3.1]
/// Story 3-7: 扩展支持 fcitxError 和 preservedText
class CapsuleStateData {
  const CapsuleStateData({
    required this.state,
    this.errorType,
    this.errorMessage,
    this.recognizedText = '',
    this.fcitxError,
    this.preservedText,
    this.polished = '',
    this.polishPartial = '',
    this.polishStage,
    this.toggleCommits = false,
    this.escReturned = false,
    this.targetChanged = false,
  });

  final CapsuleState state;
  final CapsuleErrorType? errorType;
  final String? errorMessage;
  final String recognizedText;

  /// Story 3-7: Socket 错误细化
  final FcitxError? fcitxError;

  /// Story 3-7: 提交失败时保护的文本
  final String? preservedText;

  /// 润色中：已完成的润色结果 (翻译阶段才有值，recognizedText 始终是原话)
  final String polished;

  /// 润色中：模型已生成的部分结果 (润色阶段为润色文本，翻译阶段为译文)
  final String polishPartial;

  /// 润色中：当前阶段，非润色状态为 null
  final PolishStage? polishStage;

  /// 录音中断的卡片：用户可能没看到，还以为在录音，下一次切换键仍然是停止，
  /// 上屏 [preservedText]。卡片以任何方式结束，这个约定也就结束
  final bool toggleCommits;

  /// 正在上屏，Esc 已经还给用户的应用：卡片不再提示按它
  final bool escReturned;

  /// 已复制：因为录音开始后输入位置变了，没有自动上屏
  final bool targetChanged;

  /// 错误卡片上是否有操作按钮
  /// Story 3-7 AC10: 有按钮的错误等用户处理，没有按钮的到时自动消失
  bool get hasErrorActions =>
      state == CapsuleState.error &&
      switch (errorType) {
        CapsuleErrorType.audioPermissionDenied ||
        CapsuleErrorType.textIncomplete ||
        CapsuleErrorType.unknown ||
        null =>
          false,
        _ => true,
      };

  /// 错误消息映射
  /// Story 3-8: 使用 LanguageService 国际化
  String get displayMessage {
    if (state != CapsuleState.error) return recognizedText;

    final lang = LanguageService.instance;

    // Socket 错误使用 FcitxError 细化消息
    if (errorType == CapsuleErrorType.socketError && fcitxError != null) {
      return switch (fcitxError!) {
        FcitxError.noFocus => lang.isZh ? "没有输入焦点" : "No input focus",
        FcitxError.targetChanged =>
          lang.isZh ? "输入位置已改变" : "Input focus moved",
        FcitxError.socketNotFound => lang.tr('error_fcitx_not_running'),
        FcitxError.connectionFailed => lang.tr('error_fcitx_connect'),
        FcitxError.connectionTimeout => lang.tr('error_fcitx_timeout'),
        FcitxError.sendFailed => lang.tr('error_fcitx_send'),
        FcitxError.messageTooLarge => lang.tr('error_fcitx_msg_large'),
        FcitxError.reconnectFailed => lang.tr('error_fcitx_reconnect'),
        FcitxError.socketPermissionInsecure => lang.tr('error_fcitx_perm'),
      };
    }

    return errorMessage ?? _defaultErrorMessage;
  }

  String get _defaultErrorMessage {
    final lang = LanguageService.instance;

    switch (errorType) {
      // 音频相关
      case CapsuleErrorType.audioNoDevice:
        return lang.tr('error_mic_no_device');
      case CapsuleErrorType.audioDeviceBusy:
        return lang.tr('error_mic_busy');
      case CapsuleErrorType.audioPermissionDenied:
        return lang.tr('error_mic_permission');
      case CapsuleErrorType.audioDeviceLost:
        return lang.tr('error_mic_lost');
      case CapsuleErrorType.audioInitFailed:
        return lang.tr('error_mic_init');
      // 模型相关
      case CapsuleErrorType.modelNotFound:
        return lang.tr('error_model_not_found');
      case CapsuleErrorType.modelIncomplete:
        return lang.tr('error_model_incomplete');
      case CapsuleErrorType.modelCorrupted:
        return lang.tr('error_model_corrupted');
      case CapsuleErrorType.modelLoadFailed:
        return lang.tr('error_model_load');
      // Socket 相关
      case CapsuleErrorType.socketError:
        return lang.tr('error_fcitx_general');
      // 其他
      case CapsuleErrorType.textIncomplete:
        return lang.tr('notice_text_incomplete');
      case CapsuleErrorType.unknown:
      case null:
        return lang.tr('error_unknown');
    }
  }

  /// 工厂构造函数
  factory CapsuleStateData.idle({String text = ''}) =>
      CapsuleStateData(state: CapsuleState.idle, recognizedText: text);

  factory CapsuleStateData.listening({String text = ''}) =>
      CapsuleStateData(state: CapsuleState.listening, recognizedText: text);

  factory CapsuleStateData.warmingUp() =>
      const CapsuleStateData(state: CapsuleState.warmingUp);

  factory CapsuleStateData.processing({String text = ''}) =>
      CapsuleStateData(state: CapsuleState.processing, recognizedText: text);

  /// 润色/翻译中状态
  factory CapsuleStateData.polishing({
    required String original,
    String polished = '',
    String partial = '',
    PolishStage stage = PolishStage.polishing,
  }) =>
      CapsuleStateData(
        state: CapsuleState.polishing,
        recognizedText: original,
        polished: polished,
        polishPartial: partial,
        polishStage: stage,
      );

  /// SCP-002: 已复制到剪贴板状态
  factory CapsuleStateData.copiedToClipboard(
          {String text = '', bool targetChanged = false}) =>
      CapsuleStateData(
          state: CapsuleState.copiedToClipboard,
          recognizedText: text,
          targetChanged: targetChanged);

  /// Story 3-7: 扩展 error 工厂支持 fcitxError 和 preservedText
  factory CapsuleStateData.error(
    CapsuleErrorType type, {
    String? message,
    FcitxError? fcitxError,
    String? preservedText,
    bool toggleCommits = false,
  }) =>
      CapsuleStateData(
        state: CapsuleState.error,
        errorType: type,
        errorMessage: message,
        fcitxError: fcitxError,
        preservedText: preservedText,
        toggleCommits: toggleCommits,
      );

  /// copyWith 用于状态更新
  CapsuleStateData copyWith({
    CapsuleState? state,
    CapsuleErrorType? errorType,
    String? errorMessage,
    String? recognizedText,
    FcitxError? fcitxError,
    String? preservedText,
    String? polished,
    String? polishPartial,
    PolishStage? polishStage,
    bool? toggleCommits,
    bool? escReturned,
    bool? targetChanged,
  }) {
    return CapsuleStateData(
      state: state ?? this.state,
      errorType: errorType ?? this.errorType,
      errorMessage: errorMessage ?? this.errorMessage,
      recognizedText: recognizedText ?? this.recognizedText,
      fcitxError: fcitxError ?? this.fcitxError,
      preservedText: preservedText ?? this.preservedText,
      polished: polished ?? this.polished,
      polishPartial: polishPartial ?? this.polishPartial,
      polishStage: polishStage ?? this.polishStage,
      toggleCommits: toggleCommits ?? this.toggleCommits,
      escReturned: escReturned ?? this.escReturned,
      targetChanged: targetChanged ?? this.targetChanged,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is CapsuleStateData &&
        other.state == state &&
        other.errorType == errorType &&
        other.errorMessage == errorMessage &&
        other.recognizedText == recognizedText &&
        other.fcitxError == fcitxError &&
        other.preservedText == preservedText &&
        other.polished == polished &&
        other.polishPartial == polishPartial &&
        other.polishStage == polishStage &&
        other.toggleCommits == toggleCommits &&
        other.escReturned == escReturned &&
        other.targetChanged == targetChanged;
  }

  @override
  int get hashCode =>
      state.hashCode ^
      errorType.hashCode ^
      errorMessage.hashCode ^
      recognizedText.hashCode ^
      fcitxError.hashCode ^
      preservedText.hashCode ^
      polished.hashCode ^
      polishPartial.hashCode ^
      polishStage.hashCode ^
      toggleCommits.hashCode ^
      escReturned.hashCode ^
      targetChanged.hashCode;

  @override
  String toString() =>
      'CapsuleStateData(state: $state, errorType: $errorType, '
      'text: ${recognizedText.length} 字)';
}
