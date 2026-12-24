import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/intl.dart' as intl;

import 'app_localizations_en.dart';
import 'app_localizations_zh.dart';

// ignore_for_file: type=lint

/// Callers can lookup localized strings with an instance of AppLocalizations
/// returned by `AppLocalizations.of(context)`.
///
/// Applications need to include `AppLocalizations.delegate()` in their app's
/// `localizationDelegates` list, and the locales they support in the app's
/// `supportedLocales` list. For example:
///
/// ```dart
/// import 'l10n/app_localizations.dart';
///
/// return MaterialApp(
///   localizationsDelegates: AppLocalizations.localizationsDelegates,
///   supportedLocales: AppLocalizations.supportedLocales,
///   home: MyApplicationHome(),
/// );
/// ```
///
/// ## Update pubspec.yaml
///
/// Please make sure to update your pubspec.yaml to include the following
/// packages:
///
/// ```yaml
/// dependencies:
///   # Internationalization support.
///   flutter_localizations:
///     sdk: flutter
///   intl: any # Use the pinned version from flutter_localizations
///
///   # Rest of dependencies
/// ```
///
/// ## iOS Applications
///
/// iOS applications define key application metadata, including supported
/// locales, in an Info.plist file that is built into the application bundle.
/// To configure the locales supported by your app, you’ll need to edit this
/// file.
///
/// First, open your project’s ios/Runner.xcworkspace Xcode workspace file.
/// Then, in the Project Navigator, open the Info.plist file under the Runner
/// project’s Runner folder.
///
/// Next, select the Information Property List item, select Add Item from the
/// Editor menu, then select Localizations from the pop-up menu.
///
/// Select and expand the newly-created Localizations item then, for each
/// locale your application supports, add a new item and select the locale
/// you wish to add from the pop-up menu in the Value field. This list should
/// be consistent with the languages listed in the AppLocalizations.supportedLocales
/// property.
abstract class AppLocalizations {
  AppLocalizations(String locale)
      : localeName = intl.Intl.canonicalizedLocale(locale.toString());

  final String localeName;

  static AppLocalizations? of(BuildContext context) {
    return Localizations.of<AppLocalizations>(context, AppLocalizations);
  }

  static const LocalizationsDelegate<AppLocalizations> delegate =
      _AppLocalizationsDelegate();

  /// A list of this localizations delegate along with the default localizations
  /// delegates.
  ///
  /// Returns a list of localizations delegates containing this delegate along with
  /// GlobalMaterialLocalizations.delegate, GlobalCupertinoLocalizations.delegate,
  /// and GlobalWidgetsLocalizations.delegate.
  ///
  /// Additional delegates can be added by appending to this list in
  /// MaterialApp. This list does not have to be used at all if a custom list
  /// of delegates is preferred or required.
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates =
      <LocalizationsDelegate<dynamic>>[
    delegate,
    GlobalMaterialLocalizations.delegate,
    GlobalCupertinoLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
  ];

  /// A list of this localizations delegate's supported locales.
  static const List<Locale> supportedLocales = <Locale>[
    Locale('en'),
    Locale('zh')
  ];

  /// No description provided for @appName.
  ///
  /// In zh, this message translates to:
  /// **'Nextalk'**
  String get appName;

  /// No description provided for @wizardCompleted.
  ///
  /// In zh, this message translates to:
  /// **'初始化完成！'**
  String get wizardCompleted;

  /// No description provided for @wizardSwitchManual.
  ///
  /// In zh, this message translates to:
  /// **'切换手动安装'**
  String get wizardSwitchManual;

  /// No description provided for @wizardCancel.
  ///
  /// In zh, this message translates to:
  /// **'取消'**
  String get wizardCancel;

  /// No description provided for @wizardRetry.
  ///
  /// In zh, this message translates to:
  /// **'重试'**
  String get wizardRetry;

  /// No description provided for @wizardCopyLink.
  ///
  /// In zh, this message translates to:
  /// **'复制链接'**
  String get wizardCopyLink;

  /// No description provided for @wizardOpenDir.
  ///
  /// In zh, this message translates to:
  /// **'打开目录'**
  String get wizardOpenDir;

  /// No description provided for @wizardVerify.
  ///
  /// In zh, this message translates to:
  /// **'检测模型'**
  String get wizardVerify;

  /// No description provided for @wizardAutoDownload.
  ///
  /// In zh, this message translates to:
  /// **'自动下载'**
  String get wizardAutoDownload;

  /// No description provided for @wizardCheckingStatus.
  ///
  /// In zh, this message translates to:
  /// **'检查下载状态...'**
  String get wizardCheckingStatus;

  /// No description provided for @wizardPressHotkeyHint.
  ///
  /// In zh, this message translates to:
  /// **'按下 Super+Z 开始语音输入'**
  String get wizardPressHotkeyHint;

  /// No description provided for @wizardHotkeyFallbackHint.
  ///
  /// In zh, this message translates to:
  /// **'若快捷键无效，请在系统设置中将自定义快捷键绑定到命令 nextalk-toggle'**
  String get wizardHotkeyFallbackHint;

  /// No description provided for @wizardStartUsing.
  ///
  /// In zh, this message translates to:
  /// **'开始使用'**
  String get wizardStartUsing;

  /// No description provided for @wizardManualMode.
  ///
  /// In zh, this message translates to:
  /// **'手动模式'**
  String get wizardManualMode;

  /// No description provided for @wizardModelVerifyFailed.
  ///
  /// In zh, this message translates to:
  /// **'未检测到有效模型，请确认文件已正确放置'**
  String get wizardModelVerifyFailed;

  /// No description provided for @wizardResumingDownload.
  ///
  /// In zh, this message translates to:
  /// **'检测到已下载文件，准备校验...'**
  String get wizardResumingDownload;

  /// No description provided for @wizardFirstLaunch.
  ///
  /// In zh, this message translates to:
  /// **'Nextalk 首次启动'**
  String get wizardFirstLaunch;

  /// No description provided for @wizardModelSizeHint.
  ///
  /// In zh, this message translates to:
  /// **'需要下载语音识别模型'**
  String get wizardModelSizeHint;

  /// No description provided for @wizardRecommended.
  ///
  /// In zh, this message translates to:
  /// **'(推荐)'**
  String get wizardRecommended;

  /// No description provided for @wizardManualInstallTitle.
  ///
  /// In zh, this message translates to:
  /// **'手动安装模型'**
  String get wizardManualInstallTitle;

  /// No description provided for @wizardStep1Download.
  ///
  /// In zh, this message translates to:
  /// **'下载模型文件:'**
  String get wizardStep1Download;

  /// No description provided for @wizardStep2Extract.
  ///
  /// In zh, this message translates to:
  /// **'解压并放置到:'**
  String get wizardStep2Extract;

  /// No description provided for @wizardStep3Structure.
  ///
  /// In zh, this message translates to:
  /// **'目录结构应为:'**
  String get wizardStep3Structure;

  /// No description provided for @wizardBackToAuto.
  ///
  /// In zh, this message translates to:
  /// **'返回自动下载'**
  String get wizardBackToAuto;

  /// No description provided for @wizardDownloadFailed.
  ///
  /// In zh, this message translates to:
  /// **'下载失败'**
  String get wizardDownloadFailed;

  /// No description provided for @wizardExtractingModel.
  ///
  /// In zh, this message translates to:
  /// **'解压模型...'**
  String get wizardExtractingModel;

  /// No description provided for @wizardVerifyingFile.
  ///
  /// In zh, this message translates to:
  /// **'校验文件...'**
  String get wizardVerifyingFile;

  /// No description provided for @wizardDownloadingModel.
  ///
  /// In zh, this message translates to:
  /// **'正在下载模型...'**
  String get wizardDownloadingModel;

  /// No description provided for @wizardStatusStarting.
  ///
  /// In zh, this message translates to:
  /// **'开始下载...'**
  String get wizardStatusStarting;

  /// No description provided for @wizardStatusStartingVad.
  ///
  /// In zh, this message translates to:
  /// **'开始下载 VAD 模型...'**
  String get wizardStatusStartingVad;

  /// No description provided for @wizardStatusAttempt.
  ///
  /// In zh, this message translates to:
  /// **'下载中 (尝试 {attempt}/{max})...'**
  String wizardStatusAttempt(Object attempt, Object max);

  /// No description provided for @wizardStatusDownloading.
  ///
  /// In zh, this message translates to:
  /// **'下载中: {percent}'**
  String wizardStatusDownloading(Object percent);

  /// No description provided for @wizardStatusRetrying.
  ///
  /// In zh, this message translates to:
  /// **'下载失败，3秒后重试...'**
  String get wizardStatusRetrying;

  /// No description provided for @wizardStatusDownloaded.
  ///
  /// In zh, this message translates to:
  /// **'下载完成'**
  String get wizardStatusDownloaded;

  /// No description provided for @wizardStatusVerifying.
  ///
  /// In zh, this message translates to:
  /// **'校验中...'**
  String get wizardStatusVerifying;

  /// No description provided for @wizardStatusExtracting.
  ///
  /// In zh, this message translates to:
  /// **'解压中...'**
  String get wizardStatusExtracting;

  /// No description provided for @wizardStatusExtracted.
  ///
  /// In zh, this message translates to:
  /// **'解压完成'**
  String get wizardStatusExtracted;

  /// No description provided for @wizardStatusReady.
  ///
  /// In zh, this message translates to:
  /// **'模型已就绪'**
  String get wizardStatusReady;

  /// No description provided for @wizardErrorNetwork.
  ///
  /// In zh, this message translates to:
  /// **'网络错误，请检查网络连接'**
  String get wizardErrorNetwork;

  /// No description provided for @wizardErrorDiskSpace.
  ///
  /// In zh, this message translates to:
  /// **'磁盘空间不足'**
  String get wizardErrorDiskSpace;

  /// No description provided for @wizardErrorChecksum.
  ///
  /// In zh, this message translates to:
  /// **'文件校验失败，请重新下载'**
  String get wizardErrorChecksum;

  /// No description provided for @wizardErrorExtraction.
  ///
  /// In zh, this message translates to:
  /// **'解压失败'**
  String get wizardErrorExtraction;

  /// No description provided for @wizardErrorPermission.
  ///
  /// In zh, this message translates to:
  /// **'权限不足'**
  String get wizardErrorPermission;

  /// No description provided for @wizardErrorCancelled.
  ///
  /// In zh, this message translates to:
  /// **'下载已取消'**
  String get wizardErrorCancelled;

  /// No description provided for @wizardErrorMissingProgram.
  ///
  /// In zh, this message translates to:
  /// **'没有找到 {program}，无法解压。请安装 {program} 后重试，已下载的文件会保留'**
  String wizardErrorMissingProgram(Object program);

  /// No description provided for @wizardModelNotReady.
  ///
  /// In zh, this message translates to:
  /// **'{model} 模型未就绪'**
  String wizardModelNotReady(Object model);

  /// No description provided for @wizardStepVadDownload.
  ///
  /// In zh, this message translates to:
  /// **'下载 VAD 模型 (语音活动检测):'**
  String get wizardStepVadDownload;

  /// No description provided for @wizardStepVadStructure.
  ///
  /// In zh, this message translates to:
  /// **'VAD 模型结构:'**
  String get wizardStepVadStructure;

  /// No description provided for @errorUnknown.
  ///
  /// In zh, this message translates to:
  /// **'未知错误'**
  String get errorUnknown;

  /// No description provided for @notifyLinkCopied.
  ///
  /// In zh, this message translates to:
  /// **'链接已复制到剪贴板'**
  String get notifyLinkCopied;

  /// No description provided for @actionRefresh.
  ///
  /// In zh, this message translates to:
  /// **'刷新检测'**
  String get actionRefresh;

  /// No description provided for @actionCopyText.
  ///
  /// In zh, this message translates to:
  /// **'复制文本'**
  String get actionCopyText;

  /// No description provided for @actionClose.
  ///
  /// In zh, this message translates to:
  /// **'关闭'**
  String get actionClose;

  /// No description provided for @actionRetrySubmit.
  ///
  /// In zh, this message translates to:
  /// **'重试提交'**
  String get actionRetrySubmit;

  /// No description provided for @actionDiscard.
  ///
  /// In zh, this message translates to:
  /// **'放弃'**
  String get actionDiscard;

  /// No description provided for @actionRedownload.
  ///
  /// In zh, this message translates to:
  /// **'重新下载'**
  String get actionRedownload;

  /// No description provided for @actionRetry.
  ///
  /// In zh, this message translates to:
  /// **'重试'**
  String get actionRetry;
}

class _AppLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _AppLocalizationsDelegate();

  @override
  Future<AppLocalizations> load(Locale locale) {
    return SynchronousFuture<AppLocalizations>(lookupAppLocalizations(locale));
  }

  @override
  bool isSupported(Locale locale) =>
      <String>['en', 'zh'].contains(locale.languageCode);

  @override
  bool shouldReload(_AppLocalizationsDelegate old) => false;
}

AppLocalizations lookupAppLocalizations(Locale locale) {
  // Lookup logic when only language code is specified.
  switch (locale.languageCode) {
    case 'en':
      return AppLocalizationsEn();
    case 'zh':
      return AppLocalizationsZh();
  }

  throw FlutterError(
      'AppLocalizations.delegate failed to load unsupported locale "$locale". This is likely '
      'an issue with the localizations generation tool. Please file an issue '
      'on GitHub with a reproducible sample app and the gen-l10n configuration '
      'that was used.');
}
