import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/services/audio_device_service.dart';
import 'package:voice_capsule/services/model_manager.dart';
import 'package:voice_capsule/services/settings_service.dart';
import 'package:voice_capsule/ui/settings/settings_window.dart';

class _Models extends ModelManager {
  @override
  bool isEngineReady(EngineType type) => true;
}

AudioInputDevice _device(String name) => AudioInputDevice(
    index: 0,
    paDeviceIndex: -1,
    name: name,
    description: name,
    status: DeviceAvailability.available);

void main() {
  final service = AudioDeviceService.instance;
  const failed = '音频服务没有反应，暂时读不到设备列表';
  late Completer<List<AudioInputDevice>?> list;
  late int calls;

  setUp(() {
    calls = 0;
    service
      ..invalidateCache()
      ..enumeratePulse = () {
        calls++;
        return list.future;
      };
  });
  tearDown(service.invalidateCache);

  Future<void> open(WidgetTester tester) async {
    list = Completer(); // 在假时钟里创建
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
        home: SettingsWindow(
            modelManager: _Models(),
            onClose: () {},
            onBusyChanged: (_) {},
            initialGeneral: true)));
    await tester.pump();
  }

  Future<void> expectDevices(WidgetTester tester, List<String> names) async {
    await tester.tap(find.text('系统默认'));
    await tester.pumpAndSettle();
    for (final name in names) {
      expect(find.text(name).hitTestable(), findsOneWidget);
    }
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
  }

  testWidgets('读取设备列表时设置可以用，读到之后出现在列表里', (tester) async {
    await open(tester);
    expect(find.text('录音设备'), findsOneWidget);
    expect(find.text('系统默认'), findsOneWidget);
    list.complete([_device('USB 麦克风')]);
    await tester.pump();
    await tester.pump();
    await expectDevices(tester, ['USB 麦克风']);
    expect(calls, 1);
    list = Completer()..complete([_device('蓝牙耳机')]);
    await tester.tap(find.byTooltip('刷新设备'));
    await tester.pump();
    await tester.pump();
    await expectDevices(tester, ['蓝牙耳机']);
    expect(calls, 2);
  });

  testWidgets('音频服务没有反应：到时说明原因，之后读到了照常显示', (tester) async {
    await open(tester);
    await tester.pump(const Duration(seconds: 4));
    expect(find.text(failed), findsNothing);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text(failed), findsOneWidget);
    list.complete([_device('USB 麦克风')]);
    await tester.pump();
    await tester.pump();
    expect(find.text(failed), findsNothing);
    await expectDevices(tester, ['USB 麦克风']);
  });

  group('已选的设备不在列表里', () {
    final settings = SettingsService.instance;

    /// 换成临时的配置文件，不碰用户的
    Future<void> configure(String device) {
      final dir = Directory.systemTemp.createTempSync('nextalk_devices_');
      final file = File('${dir.path}/settings.yaml')
        ..writeAsStringSync('audio:\n  input_device: $device\n');
      return IOOverrides.runZoned(settings.reload,
              createFile: (path) => Zone.root.run(() => File(
                  path == SettingsConstants.settingsFilePath
                      ? file.path
                      : path)))
          .whenComplete(() => dir.deleteSync(recursive: true));
    }

    setUp(() => configure('我的麦克风'));
    tearDown(() => configure('default'));

    final unavailable = find.text('我的麦克风 (不可用)');
    Future<void> load(
        WidgetTester tester, List<AudioInputDevice>? devices) async {
      list.complete(devices);
      await tester.pump();
      await tester.pump();
    }

    for (final (name, portAudio) in [
      ('PortAudio 也没有设备', <AudioInputDevice>[]),
      ('PortAudio 抛异常', null),
    ]) {
      testWidgets('枚举失败，$name：不说不可用，选择不变；刷新成功后才说', (tester) async {
        service.enumeratePortAudio =
            () async => portAudio ?? (throw StateError('native'));
        await open(tester);
        await load(tester, null);
        expect(unavailable, findsNothing);
        expect(find.text('我的麦克风'), findsOneWidget);
        expect(settings.audioInputDevice, '我的麦克风');

        list = Completer();
        await tester.tap(find.byTooltip('刷新设备'));
        await tester.pump();
        await load(tester, [_device('USB 麦克风')]);
        expect(unavailable, findsOneWidget);
        expect(settings.audioInputDevice, '我的麦克风');

        // 之前能用的 libpulse 失败了一次，PortAudio 的名称对不上
        service.enumeratePortAudio = () async => [_device('pipewire')];
        list = Completer();
        await tester.tap(find.byTooltip('刷新设备'));
        await tester.pump();
        await load(tester, null);
        expect(unavailable, findsNothing);
        expect(settings.audioInputDevice, '我的麦克风');
      });
    }
  });

  testWidgets('读取时关闭设置：没有遗留的计时器，迟到的结果不报错', (tester) async {
    await open(tester);
    await tester.pumpWidget(const SizedBox());
    list.complete([_device('USB 麦克风')]);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
