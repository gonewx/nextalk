// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for English (`en`).
class AppLocalizationsEn extends AppLocalizations {
  AppLocalizationsEn([String locale = 'en']) : super(locale);

  @override
  String get appName => 'Nextalk';

  @override
  String get wizardCompleted => 'Initialization Complete!';

  @override
  String get wizardSwitchManual => 'Switch to Manual Install';

  @override
  String get wizardCancel => 'Cancel';

  @override
  String get wizardRetry => 'Retry';

  @override
  String get wizardCopyLink => 'Copy Link';

  @override
  String get wizardOpenDir => 'Open Directory';

  @override
  String get wizardVerify => 'Verify Model';

  @override
  String get wizardAutoDownload => 'Auto Download';

  @override
  String get wizardCheckingStatus => 'Checking download status...';

  @override
  String get wizardPressHotkeyHint => 'Press Super+Z to start voice input';

  @override
  String get wizardHotkeyFallbackHint =>
      'If the hotkey does not work, bind a custom shortcut to the command nextalk-toggle in your system settings';

  @override
  String get wizardStartUsing => 'Start Using';

  @override
  String get wizardManualMode => 'Manual Mode';

  @override
  String get wizardModelVerifyFailed =>
      'No valid model detected, please confirm files are placed correctly';

  @override
  String get wizardResumingDownload =>
      'Detected downloaded file, preparing to verify...';

  @override
  String get wizardFirstLaunch => 'Nextalk First Launch';

  @override
  String get wizardModelSizeHint => 'Voice model download required';

  @override
  String get wizardRecommended => '(Recommended)';

  @override
  String get wizardManualInstallTitle => 'Manual Install Model';

  @override
  String get wizardStep1Download => 'Download model file:';

  @override
  String get wizardStep2Extract => 'Extract and place to:';

  @override
  String get wizardStep3Structure => 'Directory structure should be:';

  @override
  String get wizardBackToAuto => 'Back to Auto Download';

  @override
  String get wizardDownloadFailed => 'Download Failed';

  @override
  String get wizardExtractingModel => 'Extracting model...';

  @override
  String get wizardVerifyingFile => 'Verifying file...';

  @override
  String get wizardDownloadingModel => 'Downloading model...';

  @override
  String get wizardStatusStarting => 'Starting download...';

  @override
  String get wizardStatusStartingVad => 'Starting VAD model download...';

  @override
  String wizardStatusAttempt(Object attempt, Object max) {
    return 'Downloading (attempt $attempt/$max)...';
  }

  @override
  String wizardStatusDownloading(Object percent) {
    return 'Downloading: $percent';
  }

  @override
  String get wizardStatusRetrying =>
      'Download failed. Retrying in 3 seconds...';

  @override
  String get wizardStatusDownloaded => 'Download complete';

  @override
  String get wizardStatusVerifying => 'Verifying...';

  @override
  String get wizardStatusExtracting => 'Extracting...';

  @override
  String get wizardStatusExtracted => 'Extraction complete';

  @override
  String get wizardStatusReady => 'Model ready';

  @override
  String get wizardErrorNetwork => 'Network error. Check your connection';

  @override
  String get wizardErrorDiskSpace => 'Not enough disk space';

  @override
  String get wizardErrorChecksum =>
      'File verification failed. Download it again';

  @override
  String get wizardErrorExtraction => 'Extraction failed';

  @override
  String get wizardErrorPermission => 'Permission denied';

  @override
  String get wizardErrorCancelled => 'Download cancelled';

  @override
  String wizardErrorMissingProgram(Object program) {
    return 'Cannot extract: $program was not found. Install $program and retry. The downloaded file is kept';
  }

  @override
  String wizardModelNotReady(Object model) {
    return '$model model is not ready';
  }

  @override
  String get wizardStepVadDownload =>
      'Download the VAD model (voice activity detection):';

  @override
  String get wizardStepVadStructure => 'VAD model structure:';

  @override
  String get errorUnknown => 'Unknown Error';

  @override
  String get notifyLinkCopied => 'Link Copied to Clipboard';

  @override
  String get actionRefresh => 'Refresh Detection';

  @override
  String get actionCopyText => 'Copy Text';

  @override
  String get actionClose => 'Close';

  @override
  String get actionRetrySubmit => 'Retry Submit';

  @override
  String get actionDiscard => 'Discard';

  @override
  String get actionRedownload => 'Re-download';

  @override
  String get actionRetry => 'Retry';
}
