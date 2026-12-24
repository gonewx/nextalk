import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/services/audio_device_service.dart';
import 'package:voice_capsule/constants/settings_constants.dart';

import '../helpers/real_microphone.dart';

/// Story 3-9 Task 2.5, 9.1: AudioDeviceService 单元测试
void main() {
  group('AudioDeviceService', () {
    test('instance 是单例', () {
      final instance1 = AudioDeviceService.instance;
      final instance2 = AudioDeviceService.instance;
      expect(identical(instance1, instance2), isTrue);
    });

    // 假的枚举结果留在缓存里，下面的同步查询不会去问用户的音频服务
    final microphone = AudioInputDevice(
      index: 0,
      paDeviceIndex: -1,
      name: 'alsa_input.usb-device',
      description: 'USB Microphone',
      status: DeviceAvailability.available,
    );
    final service = AudioDeviceService.instance;
    var asked = 0;

    setUp(() async {
      final original = service.enumeratePulse;
      service.enumeratePulse = () async {
        asked++;
        return [microphone];
      };
      addTearDown(() {
        service.enumeratePulse = original;
        service.invalidateCache();
      });
      await service.loadInputDevices(forceRefresh: true);
      asked = 0;
    });

    test('listInputDevices() 使用 5 秒内的缓存', () {
      expect(service.listInputDevices(), [microphone]);
      expect(asked, 0);
    });

    test('forceRefresh 和 invalidateCache() 之后重新枚举', () async {
      await service.loadInputDevices();
      expect(asked, 0);
      await service.loadInputDevices(forceRefresh: true);
      expect(asked, 1);
      service.invalidateCache();
      expect(await service.loadInputDevices(), [microphone]);
      expect(asked, 2);
    });

    test('findDeviceByName() 对不存在的设备返回 -1', () {
      expect(service.findDeviceByName('__不存在的设备名称__'), -1);
    });

    test('findDeviceByName() 支持子串匹配', () {
      expect(service.findDeviceByName('als'), 0);
      expect(service.findDeviceByName('USB Mic'), 0);
    });

    test('名称的一部分对上多个设备时不猜', () {
      AudioInputDevice mic(int i, String name, String description) =>
          AudioInputDevice(
              index: i,
              paDeviceIndex: -1,
              name: name,
              description: description,
              status: DeviceAvailability.available);
      final devices = [
        mic(0, 'alsa_input.usb-a', 'USB Mic'),
        mic(1, 'alsa_input.usb-b', 'USB Mic Pro'),
      ];
      expect(service.getDevicePulseName('USB', cachedDevices: devices), isNull);
      expect(service.findDeviceByName('USB', cachedDevices: devices), -1);
      expect(service.getDevicePulseName('Pro', cachedDevices: devices),
          'alsa_input.usb-b');
      expect(service.getDevicePulseName('USB Mic', cachedDevices: devices),
          'alsa_input.usb-a');
    });

    test('真实枚举：返回列表，按名称的一部分能找到第一个设备', () {
      final devices = service.listInputDevices(forceRefresh: true);
      if (devices.isNotEmpty && devices.first.name.length > 3) {
        expect(service.findDeviceByName(devices.first.name.substring(0, 3)),
            greaterThanOrEqualTo(0));
      }
    }, skip: skipRealMicrophone);

    test('getDeviceStatus() 对无效索引返回 DeviceAvailability.busy', () {
      final status = AudioDeviceService.instance.getDeviceStatus(-1);
      expect(status, equals(DeviceAvailability.busy));
    });

    test('getDeviceStatus() 对超出范围的索引返回 DeviceAvailability.busy', () {
      final status = AudioDeviceService.instance.getDeviceStatus(9999);
      expect(status, equals(DeviceAvailability.busy));
    });
  });

  group('AudioInputDevice 数据类', () {
    test('AudioInputDevice 构造函数正确', () {
      final device = AudioInputDevice(
        index: 0,
        paDeviceIndex: 2,
        name: 'alsa_input.pci-0000_00_1f.3.analog-stereo',
        description: 'Built-in Audio Analog Stereo',
        status: DeviceAvailability.available,
      );
      expect(device.index, equals(0));
      expect(device.paDeviceIndex, equals(2));
      expect(device.name, equals('alsa_input.pci-0000_00_1f.3.analog-stereo'));
      expect(device.description, equals('Built-in Audio Analog Stereo'));
      expect(device.status, equals(DeviceAvailability.available));
    });

    test('DeviceAvailability 枚举包含预期值', () {
      expect(DeviceAvailability.values.length, equals(2));
      expect(DeviceAvailability.values.contains(DeviceAvailability.available), isTrue);
      expect(DeviceAvailability.values.contains(DeviceAvailability.busy), isTrue);
    });

    test('AudioInputDevice toString() 正确', () {
      final device = AudioInputDevice(
        index: 1,
        paDeviceIndex: 3,
        name: 'alsa_input.usb-device',
        description: 'USB Microphone',
        status: DeviceAvailability.busy,
      );
      expect(device.toString(), contains('index=1'));
      expect(device.toString(), contains('paIndex=3'));
      expect(device.toString(), contains('alsa_input.usb-device'));
    });
  });

  group('SettingsConstants 音频配置', () {
    test('keyAudioInputDevice 键名正确', () {
      expect(
        SettingsConstants.keyAudioInputDevice,
        equals('${SettingsConstants.keyPrefix}audio_input_device'),
      );
    });

    test('defaultAudioInputDevice 为 "default"', () {
      expect(SettingsConstants.defaultAudioInputDevice, equals('default'));
    });

    test('defaultSettingsYaml 包含 audio 配置块', () {
      expect(SettingsConstants.defaultSettingsYaml, contains('audio:'));
    });

    test('defaultSettingsYaml 包含 input_device 配置', () {
      expect(SettingsConstants.defaultSettingsYaml, contains('input_device:'));
    });

    test('defaultSettingsYaml input_device 默认为 default', () {
      expect(
        SettingsConstants.defaultSettingsYaml,
        contains('input_device: default'),
      );
    });
  });
}
