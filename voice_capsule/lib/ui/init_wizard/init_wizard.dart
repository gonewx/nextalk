import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../constants/capsule_colors.dart';
import '../../constants/settings_constants.dart';
import '../../l10n/app_localizations.dart';
import '../../services/model_manager.dart';
import '../../services/settings_service.dart';
import '../../services/tray_service.dart';
import '../../services/window_service.dart';
import '../../state/init_state.dart';
import 'download_progress.dart';
import 'init_mode_selector.dart';
import 'manual_install_guide.dart';

/// 模型装好后的说明：正在使用的引擎已经加载，不用再选择
String modelInstalledMessage(EngineType engine, {required bool zh}) =>
    engine == SettingsService.instance.actualEngineType
        ? (zh
            ? '模型已装好，现在就可以使用。'
            : 'The model is installed and ready to use.')
        : (zh
            ? '模型已装好，在模型列表里选择它即可使用。'
            : 'The model is installed. Select it from the model list to use it.');

/// 初始化向导容器
/// Story 3-7: 协调初始化向导各阶段的 UI 显示
class InitWizard extends StatefulWidget {
  const InitWizard({
    super.key,
    required this.modelManager,
    required this.onCompleted,
    this.targetEngineType,
    this.embedded = false,
    this.onBusyChanged,
  });

  /// 模型管理器
  final ModelManager modelManager;
  final bool embedded;
  final ValueChanged<bool>? onBusyChanged;

  /// 初始化完成回调
  final VoidCallback onCompleted;

  /// 目标引擎类型 (从托盘菜单切换引擎时传入)
  /// 如果为 null，则使用 SettingsService 中的配置或默认值
  final EngineType? targetEngineType;

  @override
  State<InitWizard> createState() => _InitWizardState();
}

class _InitWizardState extends State<InitWizard> {
  InitStateData _state = InitStateData.checking();
  bool _windowSizeSet = false;
  bool _cancelRequested = false;
  bool _downloading = false;
  bool _manualAfterCancel = false;

  /// 本页开始的下载，离开或取消时只影响它
  CancelToken? _cancelToken;

  /// 获取目标引擎类型
  /// 优先级: widget.targetEngineType > SettingsService.actualEngineType
  /// 注意：使用 actualEngineType 是因为它反映了用户实际使用/期望的引擎
  EngineType get _targetEngine {
    if (widget.targetEngineType != null) {
      return widget.targetEngineType!;
    }
    // 使用 SettingsService 的实际引擎类型（单一来源）
    return SettingsService.instance.actualEngineType;
  }

  /// 按界面语言显示的模型名称
  String get _modelTitle {
    final name = ModelConfigs.forEngine(_targetEngine).displayName;
    return Localizations.localeOf(context).languageCode == 'zh'
        ? name
        : name.replaceFirst('流式', 'Streaming').replaceFirst('离线', 'Offline');
  }

  @override
  void initState() {
    super.initState();
    // 首次渲染前设置足够大的窗口
    if (widget.embedded) {
      _state = InitStateData.selectMode();
      return;
    }
    _ensureWindowSize();
    // 检查是否有待恢复的下载/解压
    _checkPendingDownload();
  }

  @override
  void dispose() {
    if (widget.embedded) _cancelToken?.cancel();
    super.dispose();
  }

  /// 检查是否有待恢复的下载
  Future<void> _checkPendingDownload() async {
    final (exists, downloaded, expected) =
        await widget.modelManager.checkTempFileStatus();

    if (!mounted) return;

    if (exists && expected > 0) {
      if (downloaded >= expected) {
        // 文件已完整下载，直接开始校验和解压
        final l10n = AppLocalizations.of(context);
        setState(() {
          _state = InitStateData(
            phase: InitPhase.verifying,
            progress: 0.6,
            statusMessage: l10n?.wizardResumingDownload ?? '检测到已下载文件，准备校验...',
          );
        });
        // 自动继续校验和解压流程
        _resumeFromVerification();
      } else {
        // 文件部分下载，显示断点续传进度
        final progress = downloaded / expected;
        setState(() {
          _state = InitStateData.downloading(
            progress: progress * 0.6, // 下载占 60%
            downloaded: downloaded,
            total: expected,
          );
        });
        // 3秒后自动继续下载（给用户看到进度的时间）
        await Future.delayed(const Duration(seconds: 2));
        if (mounted) {
          _startAutoDownload();
        }
      }
    } else {
      // 没有临时文件，显示选择界面
      setState(() {
        _state = InitStateData.selectMode();
      });
    }
  }

  /// 从校验阶段恢复（临时文件已完整）
  Future<void> _resumeFromVerification() async {
    final cancelToken = _cancelToken = CancelToken();
    try {
      // 使用目标引擎类型
      final engineType = _targetEngine;

      final ModelError error;
      if (engineType != EngineType.zipformer) {
        // 离线引擎需要下载模型 + VAD
        error = await widget.modelManager.ensureOfflineEngineReady(
          engineType,
          cancelToken: cancelToken,
          onProgress: (progress, status, {int downloaded = 0, int total = 0}) {
            if (!mounted) return;
            setState(() {
              if (progress >= 0.7 || status.step == ModelStep.extracting) {
                _state = InitStateData.extracting(progress);
              } else {
                _state = InitStateData(
                  phase: InitPhase.verifying,
                  progress: progress,
                  status: status,
                );
              }
            });
          },
        );
      } else {
        // Zipformer 只需要下载模型
        error = await widget.modelManager.ensureModelReadyForEngine(
          EngineType.zipformer,
          cancelToken: cancelToken,
          onProgress: (progress, status, {int downloaded = 0, int total = 0}) {
            if (!mounted) return;
            setState(() {
              if (progress >= 0.7 || status.step == ModelStep.extracting) {
                _state = InitStateData.extracting(progress);
              } else {
                _state = InitStateData(
                  phase: InitPhase.verifying,
                  progress: progress,
                  status: status,
                );
              }
            });
          },
        );
      }

      if (!mounted) return;

      if (error == ModelError.none) {
        _complete();
      } else {
        setState(() {
          _state = InitStateData.error(error);
        });
        // 错误时更新托盘状态
        TrayService.instance.updateStatus(TrayStatus.error);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _state = InitStateData.error(
            ModelError.networkError,
            message: e.toString(),
          );
        });
        // 错误时更新托盘状态
        TrayService.instance.updateStatus(TrayStatus.error);
      }
    }
  }

  /// 模型已装好：显示完成页，再通知加载
  Future<void> _complete() async {
    setState(() {
      _state = InitStateData.completed();
    });
    // 完成时确保托盘状态正常
    TrayService.instance.updateStatus(TrayStatus.normal);
    // 加载模型会占住界面线程，先留时间画出完成页。
    // 不等 endOfFrame：窗口最小化时不出帧，会一直等下去
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await SettingsService.instance.onModelInstalled?.call();
  }

  /// 确保窗口足够大以容纳内容
  void _ensureWindowSize() {
    if (!_windowSizeSet) {
      _windowSizeSet = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        WindowService.instance.setInitWizardSize();
      });
    }
  }

  /// 开始自动下载
  Future<void> _startAutoDownload() async {
    if (_downloading) return;
    _downloading = true;
    _manualAfterCancel = false;
    _cancelRequested = false;
    final cancelToken = _cancelToken = CancelToken();
    widget.onBusyChanged?.call(true);
    setState(() {
      _state = InitStateData.downloading(
        progress: 0,
        downloaded: 0,
        total: 0,
      );
    });

    // 确保 UI 有机会更新，显示下载开始状态
    await Future<void>.delayed(Duration.zero);

    if (!mounted) return;

    try {
      // 使用目标引擎类型
      final engineType = _targetEngine;

      final ModelError error;
      if (engineType != EngineType.zipformer) {
        // 离线引擎需要下载模型 + VAD
        error = await widget.modelManager.ensureOfflineEngineReady(
          engineType,
          cancelToken: cancelToken,
          onProgress: _onDownloadProgress,
        );
      } else {
        // Zipformer 只需要下载模型
        error = await widget.modelManager.ensureModelReadyForEngine(
          EngineType.zipformer,
          cancelToken: cancelToken,
          onProgress: _onDownloadProgress,
        );
      }

      if (!mounted) return;

      if (_cancelRequested) {
        setState(() => _state = _manualAfterCancel
            ? InitStateData.manualGuide()
            : InitStateData.selectMode());
      } else if (error == ModelError.none) {
        // 下载完成，显示完成界面
        _complete();
      } else {
        // 下载失败
        setState(() {
          _state = InitStateData.error(error);
        });
        // 错误时更新托盘状态
        TrayService.instance.updateStatus(TrayStatus.error);
      }
    } on Exception catch (e) {
      if (!mounted) return;
      // 下载失败
      setState(() {
        _state = InitStateData.error(
          ModelError.networkError,
          message: e.toString(),
        );
      });
      // 错误时更新托盘状态
      TrayService.instance.updateStatus(TrayStatus.error);
    } finally {
      _downloading = false;
      if (mounted) widget.onBusyChanged?.call(false);
    }
  }

  /// 下载进度回调
  void _onDownloadProgress(double progress, ModelProgress status,
      {int downloaded = 0, int total = 0}) {
    if (!mounted || _cancelRequested) return;
    // 离线引擎的 ASR / VAD 分阶段汇总后，进度数值不能用来推断当前阶段。
    final phase = switch (status.step) {
      ModelStep.extracting || ModelStep.extracted => InitPhase.extracting,
      ModelStep.verifying => InitPhase.verifying,
      _ => InitPhase.downloading,
    };
    setState(() {
      _state = InitStateData(
          phase: phase,
          progress: progress.clamp(0.0, 1.0),
          status: status,
          downloadedBytes: downloaded,
          totalBytes: total);
    });
  }

  /// 切换到手动安装
  void _switchToManual() {
    if (_downloading) {
      _manualAfterCancel = true;
      _cancelDownload();
      return;
    }
    setState(() => _state = InitStateData.manualGuide());
  }

  /// 切换到自动下载
  void _switchToAuto() {
    setState(() {
      _state = InitStateData.selectMode();
    });
  }

  /// 取消下载
  void _cancelDownload() {
    setState(() => _cancelRequested = true);
    _cancelToken?.cancel();
    // 取消下载后恢复托盘状态为正常
    TrayService.instance.updateStatus(TrayStatus.normal);
  }

  /// 复制下载链接
  /// Story 3-8: 使用国际化文本
  /// Story 2-7: 支持复制不同引擎的 URL
  Future<void> _copyLink(String url) async {
    await Clipboard.setData(
      ClipboardData(text: url),
    );
    if (mounted) {
      final l10n = AppLocalizations.of(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n?.notifyLinkCopied ?? '链接已复制到剪贴板'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  /// 打开模型目录
  Future<void> _openDirectory() async {
    await widget.modelManager.openModelDirectory();
  }

  /// 验证模型
  /// Story 2-7: 支持验证当前引擎的模型（离线引擎还需要验证 VAD）
  Future<void> _verifyModel() async {
    setState(() {
      _state = InitStateData.verifying();
    });

    // 使用目标引擎类型
    final engineType = _targetEngine;

    // 检查 ASR 模型状态
    final asrStatus = widget.modelManager.checkModelStatusForEngine(engineType);

    // 离线引擎还需要检查 VAD 模型
    bool vadReady = true;
    if (engineType != EngineType.zipformer) {
      final vadStatus = widget.modelManager.checkVadModelStatus();
      vadReady = vadStatus == ModelStatus.ready;
    }

    if (asrStatus == ModelStatus.ready && vadReady) {
      _complete();
    } else {
      final l10n = AppLocalizations.of(context);
      String errorMsg = l10n?.wizardModelVerifyFailed ?? '未检测到有效模型，请确认文件已正确放置';
      if (asrStatus != ModelStatus.ready) {
        errorMsg =
            l10n?.wizardModelNotReady(_modelTitle) ?? '$_modelTitle 模型未就绪';
      } else if (!vadReady) {
        errorMsg = l10n?.wizardModelNotReady('VAD') ?? 'VAD 模型未就绪';
      }
      setState(() {
        _state = InitStateData.error(
          ModelError.none,
          message: errorMsg,
        );
      });
      // 验证失败时更新托盘状态为警告
      TrayService.instance.updateStatus(TrayStatus.warning);

      // 2秒后回到手动安装页面
      await Future.delayed(const Duration(seconds: 2));
      if (mounted) {
        setState(() {
          _state = InitStateData.manualGuide();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.embedded) {
      return SingleChildScrollView(
          child: Center(
              child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  child: _buildContent())));
    }
    return GestureDetector(
      // 支持拖动窗口
      onPanStart: (_) => WindowService.instance.startDragging(),
      child: Center(
        child: SingleChildScrollView(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Stack(
              children: [
                _buildContent(),
                // 关闭按钮
                Positioned(
                  top: 8,
                  right: 8,
                  child: IconButton(
                    onPressed: _onClose,
                    icon: const Icon(Icons.close,
                        color: Colors.white54, size: 20),
                    tooltip: '退出',
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 关闭/退出应用
  void _onClose() {
    // 如果已经完成初始化，则标记完成并隐藏窗口
    // 这样下次按快捷键时会直接显示主界面
    if (_state.phase == InitPhase.completed) {
      widget.onCompleted();
      return;
    }
    // 其他状态下退出应用
    SystemNavigator.pop();
  }

  Widget _buildContent() {
    switch (_state.phase) {
      case InitPhase.selectingMode:
        return InitModeSelector(
          title: widget.embedded ? _modelTitle : null,
          onAutoDownload: _startAutoDownload,
          onManualInstall: _switchToManual,
        );

      case InitPhase.downloading:
      case InitPhase.extracting:
      case InitPhase.verifying:
      case InitPhase.error:
        return DownloadProgress(
          state: _state,
          cancelling: _cancelRequested && _downloading,
          onSwitchToManual: _switchToManual,
          onCancel: _cancelDownload,
          onRetry: _state.canRetry ? _startAutoDownload : null,
        );

      case InitPhase.manualGuide:
        // Story 2-7: 根据目标引擎类型动态显示下载说明
        final engineType = _targetEngine;
        final needsVad = engineType != EngineType.zipformer;

        return ManualInstallGuide(
          onCopyLink: _copyLink,
          onOpenDirectory: _openDirectory,
          onVerifyModel: _verifyModel,
          onSwitchToAuto: _switchToAuto,
          engineType: engineType,
          modelUrl:
              widget.modelManager.getDefaultDownloadUrlForEngine(engineType),
          targetPath: ModelManager.modelDirectory,
          expectedStructure:
              widget.modelManager.getExpectedStructureForEngine(engineType),
          vadUrl: needsVad ? widget.modelManager.vadDownloadUrl : null,
          vadExpectedStructure:
              needsVad ? widget.modelManager.vadExpectedStructure : null,
        );

      case InitPhase.checkingModel:
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 16),
              Text(
                AppLocalizations.of(context)?.wizardCheckingStatus ??
                    '检查下载状态...',
                style: const TextStyle(color: Colors.white70),
              ),
            ],
          ),
        );

      case InitPhase.completed:
        return _buildCompletedUI();
    }
  }

  /// 构建完成提示界面
  /// Story 3-8: 使用国际化文本 (AC9)
  Widget _buildCompletedUI() {
    final l10n = AppLocalizations.of(context);

    return Container(
      padding: const EdgeInsets.all(32),
      decoration: BoxDecoration(
        color: const Color(0xFF242424),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white12),
        boxShadow: [
          BoxShadow(
            color: CapsuleColors.shadow,
            blurRadius: 20,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            Icons.check_circle,
            color: Colors.green,
            size: 64,
          ),
          const SizedBox(height: 16),
          Text(
            '🎉 ${l10n?.wizardCompleted ?? '初始化完成！'}',
            style: TextStyle(
              color: CapsuleColors.textWhite,
              fontSize: 20,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            // Story 3-10: 默认快捷键统一为 Alt+Space（Portal 与系统回退共用）
            widget.embedded
                ? modelInstalledMessage(_targetEngine,
                    zh: Localizations.localeOf(context).languageCode == 'zh')
                : (l10n?.wizardPressHotkeyHint ?? '按下 Super+Z 开始语音输入'),
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 14,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          // Story 3-10 AC5: 回退模式引导指向 nextalk-toggle（与 deb/rpm postinst 一致）
          Text(
            l10n?.wizardHotkeyFallbackHint ??
                '若快捷键无效，请在系统设置中将自定义快捷键绑定到命令 nextalk-toggle',
            style: const TextStyle(
              color: Colors.white38,
              fontSize: 12,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 24),
          ElevatedButton(
            onPressed: widget.onCompleted,
            style: ElevatedButton.styleFrom(
              backgroundColor: CapsuleColors.accentRed,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 12),
            ),
            child: Text(widget.embedded
                ? (Localizations.localeOf(context).languageCode == 'zh'
                    ? '返回模型选择'
                    : 'Back to models')
                : (l10n?.wizardStartUsing ?? '开始使用')),
          ),
        ],
      ),
    );
  }
}
