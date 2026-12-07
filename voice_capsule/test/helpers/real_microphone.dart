import 'dart:io';

/// 打开真实麦克风或枚举真实录音设备的用例默认跳过：会录下用户的声音，也会和正在用的
/// 录音抢设备。
/// 要运行时设 `NEXTALK_TEST_MICROPHONE=1`
final Object skipRealMicrophone =
    Platform.environment['NEXTALK_TEST_MICROPHONE'] == '1'
        ? false
        : '会使用真实录音设备；设 NEXTALK_TEST_MICROPHONE=1 才运行';
