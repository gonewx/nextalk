import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:voice_capsule/services/update_service.dart';

const deb = UpdateTarget('deb', 'amd64', '/usr/bin/apt-get');
const rpm = UpdateTarget('rpm', 'x86_64', '/usr/bin/dnf');
const arch = UpdateTarget('pkg.tar.zst', 'x86_64', '/usr/bin/pacman');
final bytes = utf8.encode('verified test package');
Map<String, dynamic> releaseJson(
    {bool rpmPackage = false, bool archPackage = false}) {
  final name = archPackage
      ? 'nextalk-0.5.0-1-x86_64.pkg.tar.zst'
      : rpmPackage
          ? 'nextalk-0.5.0-1.x86_64.rpm'
          : 'nextalk_0.5.0-1_amd64.deb';
  return {
    'tag_name': 'v0.5.0',
    'draft': false,
    'prerelease': false,
    'body': '更新说明',
    'assets': [
      {
        'name': name,
        'browser_download_url':
            'https://github.com/gonewx/nextalk/releases/download/v0.5.0/$name',
        'size': bytes.length,
        'digest': 'sha256:${sha256.convert(bytes)}'
      }
    ],
  };
}

class FakeAdapter implements HttpClientAdapter {
  Map<String, dynamic> json = releaseJson();
  List<int> package = bytes;
  int status = 200;
  int calls = 0;
  Completer<void>? gate;
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    calls++;
    if (gate != null) await gate!.future;
    final api = options.uri.host == 'api.github.com';
    return ResponseBody.fromBytes(
        api ? utf8.encode(jsonEncode(json)) : package, status,
        headers: {
          Headers.contentTypeHeader: [
            api ? 'application/json' : 'application/octet-stream'
          ],
          if (!api) Headers.contentLengthHeader: ['${package.length}']
        });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('版本按数字比较，拒绝开发版与预发布', () {
    expect(compareReleaseVersions('v0.10.0', '0.9.9'), greaterThan(0));
    expect(compareReleaseVersions('0.4.1', '0.4.1+1'), 0);
    expect(compareReleaseVersions('0.4.0', '0.4.1'), lessThan(0));
    for (final v in ['dev', '0.5.0-rc1', 'bad', '00.5.0']) {
      expect(compareReleaseVersions(v, '0.4.1'), isNull);
    }
  });
  test('DEB 与 RPM 精确匹配版本和架构', () {
    expect(
        UpdateRelease.parse(releaseJson(), '0.4.1', deb)!.canInstall, isTrue);
    expect(
        UpdateRelease.parse(releaseJson(rpmPackage: true), '0.4.1', rpm)!
            .canInstall,
        isTrue);
    expect(
        UpdateRelease.parse(releaseJson(), '0.4.1', rpm)!.canInstall, isFalse);
    expect(
        UpdateRelease.parse(releaseJson(), '0.4.1', null)!.canInstall, isFalse);
  });
  test('Arch 包精确匹配版本和架构，使用 pacman -U', () {
    expect(
        UpdateRelease.parse(releaseJson(archPackage: true), '0.4.1', arch)!
            .canInstall,
        isTrue);
    expect(
        UpdateRelease.parse(releaseJson(rpmPackage: true), '0.4.1', arch)!
            .canInstall,
        isFalse);
    expect(
        UpdateRelease.parse(releaseJson(archPackage: true), '0.4.1', rpm)!
            .canInstall,
        isFalse);
    expect(
        arch
            .assetPattern('0.5.0')
            .hasMatch('nextalk-0.5.0-1-x86_64.pkg.tar.zst.sig'),
        isFalse);
    expect(arch.installArguments, ['/usr/bin/pacman', '-U', '--noconfirm']);
    expect(rpm.installArguments, ['/usr/bin/dnf', 'install', '-y']);
  });

  group('以 root 执行的安装步骤', () {
    late Directory dir;
    late File package, installed, installer;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('nextalk-root-step-');
      package = File('${dir.path}/p.deb')..writeAsBytesSync(bytes);
      installed = File('${dir.path}/installed');
      // 记下拿到的路径和内容，代替包管理器
      installer = File('${dir.path}/installer')
        ..writeAsStringSync('#!/bin/sh\nprintf "%s\\n" "\$@" > ${dir.path}/args\n'
            'for last; do :; done\ncp "\$last" ${installed.path}\n'
            'stat -c "%a" "\$(dirname "\$last")" > ${dir.path}/mode\n');
      Process.runSync('chmod', ['+x', installer.path]);
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<ProcessResult> run([String? digest]) {
      final command = UpdateTarget('deb', 'amd64', installer.path)
          .installCommand(package.path,
              digest: digest ?? '${sha256.convert(bytes)}', size: bytes.length);
      return Process.run(command.first, command.sublist(1));
    }

    test('安装的是核对过的副本，不是用户能改的那一份', () async {
      final result = await run();
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(installed.readAsBytesSync(), bytes);
      final args = File('${dir.path}/args').readAsLinesSync();
      expect(args.take(2), ['install', '-y']);
      expect(args.last, isNot(startsWith(dir.path)));
      expect(args.last, endsWith('.deb'));
      expect(File('${dir.path}/mode').readAsStringSync().trim(), '700');
      expect(File(args.last).parent.existsSync(), isFalse, reason: '装完删除副本');
    });

    test('授权期间被换掉的包不安装', () async {
      package.writeAsBytesSync(List.filled(bytes.length, 65));
      expect((await run()).exitCode, UpdateTarget.replacedExitCode);
      expect(installed.existsSync(), isFalse);
      package.writeAsBytesSync([...bytes, 65]);
      expect((await run()).exitCode, UpdateTarget.replacedExitCode);
      expect(installed.existsSync(), isFalse);
    });

    test('换成读不完的设备文件时也会结束', () async {
      package.deleteSync();
      Link(package.path).createSync('/dev/zero');
      expect((await run()).exitCode, UpdateTarget.replacedExitCode);
      expect(installed.existsSync(), isFalse);
    });

    test('包管理器失败时原样返回退出码', () async {
      installer.writeAsStringSync('#!/bin/sh\nexit 100\n');
      expect((await run()).exitCode, 100);
    });
  });
  test('拒绝草稿、预发布、相同版本和降级', () {
    for (final key in ['draft', 'prerelease']) {
      expect(UpdateRelease.parse(releaseJson()..[key] = true, '0.4.1', deb),
          isNull);
    }
    expect(UpdateRelease.parse(releaseJson(), '0.5.0', deb), isNull);
    expect(UpdateRelease.parse(releaseJson(), '1.0.0', deb), isNull);
  });
  test('拒绝外部下载地址、错版本和缺失摘要', () {
    for (final url in [
      'http://github.com/gonewx/nextalk/releases/download/v0.5.0/nextalk_0.5.0-1_amd64.deb',
      'https://evil.test/package.deb',
      'https://github.com/other/nextalk/releases/download/v0.5.0/nextalk_0.5.0-1_amd64.deb',
      'https://github.com/gonewx/nextalk/releases/download/v0.6.0/nextalk_0.5.0-1_amd64.deb'
    ]) {
      final json = releaseJson();
      json['assets'][0]['browser_download_url'] = url;
      expect(UpdateRelease.parse(json, '0.4.1', deb)!.canInstall, isFalse);
    }
    final json = releaseJson();
    json['assets'][0].remove('digest');
    expect(UpdateRelease.parse(json, '0.4.1', deb)!.canInstall, isFalse);
  });

  late FakeAdapter adapter;
  late UpdateService service;
  late Directory temp;
  late List<List<String>> commands;
  late int installExit;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    adapter = FakeAdapter();
    commands = [];
    installExit = 0;
    temp = await Directory.systemTemp.createTemp('nextalk-update-test-');
    service = UpdateService(
        dio: Dio()..httpClientAdapter = adapter,
        currentVersion: '0.4.1',
        detectTarget: () async => deb,
        createTemp: () => temp.createTemp('download-'),
        run: (exe, args) async {
          commands.add([exe, ...args]);
          final package = args.firstWhere((a) => a.startsWith(temp.path));
          expect(await File(package).readAsBytes(), bytes);
          expect(args, contains('${sha256.convert(bytes)}'));
          return ProcessResult(1, installExit, '', '');
        });
  });
  tearDown(() async {
    service.dispose();
    await temp.delete(recursive: true);
  });

  test('校验成功后只执行固定包管理命令，完成后清理文件', () async {
    await service.check();
    expect(service.phase, UpdatePhase.available);
    await service.install(canInstall: () => true);
    expect(service.phase, UpdatePhase.installed);
    expect(commands.single.take(3), ['/usr/bin/pkexec', '/bin/sh', '-c']);
    expect(commands.single, containsAllInOrder(deb.installArguments));
    expect(await temp.list().toList(), isEmpty);
    await service.install(canInstall: () => true);
    expect(commands.length, 1);
  });
  test('SHA256 不一致禁止安装', () async {
    adapter.package = List.filled(bytes.length, 65);
    await service.check();
    await service.install(canInstall: () => true);
    expect(service.error, 'checksum');
    expect(commands, isEmpty);
    expect(await temp.list().toList(), isEmpty);
  });
  test('大小不一致禁止安装', () async {
    adapter.package = [1];
    await service.check();
    await service.install(canInstall: () => true);
    expect(service.error, 'checksum');
    expect(commands, isEmpty);
  });
  test('录音中拒绝下载；下载完成再次检查状态', () async {
    await service.check();
    await service.install(canInstall: () => false);
    expect(service.error, 'recording');
    expect(adapter.calls, 1);
    var checks = 0;
    await service.install(canInstall: () => ++checks == 1);
    expect(service.error, 'recording');
    expect(commands, isEmpty);
  });
  test('取消授权后可重试', () async {
    await service.check();
    installExit = 126;
    await service.install(canInstall: () => true);
    expect(service.error, 'authorization');
    installExit = 0;
    await service.install(canInstall: () => true);
    expect(service.phase, UpdatePhase.installed);
  });
  test('安装前包被换掉：报告校验失败', () async {
    await service.check();
    installExit = UpdateTarget.replacedExitCode;
    await service.install(canInstall: () => true);
    expect(service.phase, UpdatePhase.failed);
    expect(service.error, 'checksum');
  });
  test('包管理器失败不报告成功', () async {
    await service.check();
    installExit = 100;
    await service.install(canInstall: () => true);
    expect(service.phase, UpdatePhase.failed);
    expect(service.error, 'install');
  });
  test('后台检查静默失败，手动检查展示错误', () async {
    adapter.status = 403;
    await service.check(background: true);
    expect(service.phase, UpdatePhase.idle);
    expect(service.error, isNull);
    await service.check();
    expect(service.error, 'check');
  });
  test('自动检查每日节流，手动检查可绕过；开关持久化', () async {
    await service.start();
    await service.check(background: true);
    await service.check(background: true);
    expect(adapter.calls, 1);
    await service.check();
    expect(adapter.calls, 2);
    await service.setAutoCheck(false);
    expect((await SharedPreferences.getInstance()).getBool('updates.autoCheck'),
        false);
    await service.check(background: true);
    expect(adapter.calls, 2);
  });
  test('后台检查失败后不等一天：下一次照常检查，成功后才节流', () async {
    await service.start();
    adapter.status = 503;
    await service.check(background: true);
    adapter.status = 200;
    await service.check(background: true);
    expect(adapter.calls, 2);
    await service.check(background: true);
    expect(adapter.calls, 2);
  });
  test('便携版和自己编译的程序不提供自动安装', () async {
    expect(UpdateTarget.isPackaged('/opt/nextalk/nextalk'), isTrue);
    expect(UpdateTarget.isPackaged('/home/u/nextalk-0.9.1/nextalk'), isFalse);
    expect(UpdateTarget.isPackaged('/opt/nextalk-portable/nextalk'), isFalse);
    // 测试程序自己不在 /opt/nextalk
    expect(await UpdateTarget.detect(), isNull);
  });
  test('并发检查不重复请求', () async {
    adapter.gate = Completer<void>();
    final first = service.check();
    await service.check();
    adapter.gate!.complete();
    await first;
    expect(adapter.calls, 1);
  });
  test('下载可取消，不进入安装', () async {
    await service.check();
    adapter.gate = Completer<void>();
    final install = service.install(canInstall: () => true);
    service.cancelDownload();
    adapter.gate!.complete();
    await install;
    expect(service.phase, UpdatePhase.available);
    expect(commands, isEmpty);
  });
  test('错误响应不能误报为最新版本', () async {
    adapter.json = {'message': 'unexpected response'};
    await service.check();
    expect(service.phase, UpdatePhase.failed);
    expect(service.error, 'check');
  });
  test('下载中重复安装不启动第二个任务', () async {
    await service.check();
    adapter.gate = Completer<void>();
    final first = service.install(canInstall: () => true);
    await service.install(canInstall: () => true);
    adapter.gate!.complete();
    await first;
    expect(commands.length, 1);
  });
}
