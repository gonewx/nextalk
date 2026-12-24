import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/hotkey_constants.dart';
import 'package:voice_capsule/services/hotkey_service.dart';
import 'package:voice_capsule/services/portal_hotkey_service.dart';

/// Story 3-10: PortalHotkeyService 单元测试
///
/// 用 FakeGlobalShortcutsBackend 注入替换真实 D-Bus 层，验证编排逻辑：
/// - 探测成功 → 注册；接口缺失 / 版本过低 → 降级
/// - CreateSession/BindShortcuts 失败 → 降级并清理 session
/// - Activated 信号按 session + id 过滤后触发回调（AC2）
/// - 单次运行禁止重复重绑（AC3）
/// - dispose 关闭 session（AC7）
///
/// Mock 模式参考 test/services/ 既有 service 测试的构造注入 + fake 依赖惯例。

/// 可编程的 D-Bus 层伪实现
class FakeGlobalShortcutsBackend implements GlobalShortcutsBackend {
  FakeGlobalShortcutsBackend({
    this.version = 2,
    this.versionError,
    this.createError,
    this.bindError,
    this.sessionHandle = '/org/freedesktop/portal/desktop/session/fake/s1',
  });

  /// 探测返回的 version
  int version;

  /// 若非 null，getVersion 抛出此错误（模拟接口缺失）
  Object? versionError;

  /// 若非 null，createSession 抛出此错误
  Object? createError;

  /// 若非 null，bindShortcuts 抛出此错误
  Object? bindError;

  String sessionHandle;

  final _activatedController =
      StreamController<PortalShortcutActivation>.broadcast();

  // 调用记录（供断言）
  int getVersionCalls = 0;
  int createSessionCalls = 0;
  int bindShortcutsCalls = 0;
  final List<String> closedSessions = [];
  bool disposed = false;
  List<PortalShortcutBinding>? lastBoundShortcuts;

  /// 测试触发一次激活
  void emitActivated(String session, String shortcutId) {
    _activatedController.add(PortalShortcutActivation(session, shortcutId));
  }

  @override
  Future<int> getVersion() async {
    getVersionCalls++;
    if (versionError != null) throw versionError!;
    return version;
  }

  @override
  Future<String> createSession(String sessionToken) async {
    createSessionCalls++;
    if (createError != null) throw createError!;
    return sessionHandle;
  }

  /// 模拟快捷键失效，见 [GlobalShortcutsBackend.onSessionLost]
  final lost = StreamController<String?>.broadcast();
  @override
  Stream<String?> get onSessionLost => lost.stream;

  /// BindShortcuts 返回的按键说明
  Map<String, String>? triggers;

  @override
  Future<Map<String, String>?> bindShortcuts(
    String sessionHandle,
    List<PortalShortcutBinding> shortcuts,
  ) async {
    bindShortcutsCalls++;
    lastBoundShortcuts = shortcuts;
    if (bindError != null) throw bindError!;
    return triggers;
  }

  @override
  Stream<PortalShortcutActivation> get onActivated =>
      _activatedController.stream;

  @override
  Future<void> closeSession(String sessionHandle) async {
    closedSessions.add(sessionHandle);
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await _activatedController.close();
  }
}

/// 私有总线上的假 portal，可以退出再重新启动
class _Portal extends DBusObject {
  _Portal() : super(DBusObjectPath('/org/freedesktop/portal/desktop'));
  static const session = '/org/freedesktop/portal/desktop/session/t/s';
  int binds = 0;
  int sessions = 0;

  /// 不回复 BindShortcuts，相当于授权框一直开着
  bool silent = false;

  @override
  Future<DBusMethodResponse> getProperty(String interface, String name) async =>
      DBusGetPropertyResponse(const DBusUint32(1));

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    final request = DBusObjectPath('/request/r${binds + sessions}');
    final creating = call.name == 'CreateSession';
    if (creating) {
      sessions++;
    } else {
      binds++;
      if (silent) return DBusMethodSuccessResponse([request]);
    }
    final handle = '$session$sessions';
    // 先回方法再发 Response
    unawaited(Future<void>.delayed(
        const Duration(milliseconds: 20),
        () => client?.emitSignal(
                path: request,
                interface: 'org.freedesktop.portal.Request',
                name: 'Response',
                values: [
                  const DBusUint32(0),
                  DBusDict.stringVariant(
                      creating ? {'session_handle': DBusString(handle)} : {})
                ])));
    return DBusMethodSuccessResponse([request]);
  }

  Future<void> emit(String interface, String name, String path,
          [List<DBusValue> values = const []]) =>
      client!.emitSignal(
          path: DBusObjectPath(path),
          interface: interface,
          name: name,
          values: values);

  Future<void> activate() => emit(
          HotkeyConstants.portalInterface, 'Activated', path.value, [
        DBusObjectPath('$session$sessions'),
        const DBusString(HotkeyConstants.portalShortcutId),
        const DBusUint64(0),
        DBusDict.stringVariant({})
      ]);
}

void main() {
  group('快捷键失效后重新注册', () {
    const now = [Duration.zero, Duration.zero, Duration.zero];

    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 500 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(done(), isTrue);
    }

    tearDown(() => HotkeyService.instance.hotkeyMode = HotkeyMode.system);

    group('私有总线', () {
      late Directory dir;
      late DBusAddress address;
      late _Portal portal;
      late DBusClient owner;
      late PortalHotkeyService service;
      var activated = 0;

      Future<void> startPortal() async {
        owner = DBusClient(address);
        portal = _Portal();
        await owner.registerObject(portal);
        await owner.requestName('org.freedesktop.portal.Desktop');
      }

      setUp(() async {
        dir = await Directory.systemTemp.createTemp('nt-gs');
        final server = DBusServer();
        address = await server.listenAddress(DBusAddress.unix(dir: dir));
        await startPortal();
        activated = 0;
        service = PortalHotkeyService(
          backend: DBusGlobalShortcutsBackend(client: DBusClient(address)),
          onActivated: () async => activated++,
          retryDelays: const [
            Duration(milliseconds: 100),
            Duration(milliseconds: 100),
            Duration(milliseconds: 100)
          ],
        );
        addTearDown(() async {
          await service.dispose();
          await owner.close();
          await server.close();
          await dir.delete(recursive: true);
        });
        expect(
            await service.register(), PortalRegistrationResult.registered);
      });

      test('portal 重启后快捷键仍然有效', () async {
        await owner.close();
        await startPortal();
        await until(() => service.isRegistered && portal.binds == 1);
        await portal.activate();
        await until(() => activated == 1);
      });

      test('session 被关闭后重新注册，别的 session 不影响', () async {
        await portal.emit('org.freedesktop.portal.Session', 'Closed',
            '${_Portal.session}other');
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(portal.binds, 1);
        await portal.emit('org.freedesktop.portal.Session', 'Closed',
            '${_Portal.session}1');
        await until(() => service.isRegistered && portal.binds == 2);
        await portal.activate();
        await until(() => activated == 1);
      });

      test('重新注册途中 portal 又退出：不等到超时，继续重试', () async {
        portal.silent = true;
        await portal.emit('org.freedesktop.portal.Session', 'Closed',
            '${_Portal.session}1');
        await until(() => portal.binds == 2);
        await owner.close();
        await startPortal();
        await until(() => service.isRegistered && portal.binds == 1);
      });
    });

    test('一直失效时只试有限几次，最后按手动绑定显示', () async {
      final backend = FakeGlobalShortcutsBackend();
      final service = PortalHotkeyService(
          backend: backend, onActivated: () async {}, retryDelays: now);
      await service.register();
      HotkeyService.instance.hotkeyMode = service.mode;
      expect(service.mode, HotkeyMode.portal);
      for (var i = 0; i < 6; i++) {
        backend.lost.add(null);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(backend.createSessionCalls, 4);
      expect(HotkeyService.instance.hotkeyMode, HotkeyMode.system);
    });

    test('正常工作一段时间后，次数重新计算', () async {
      final backend = FakeGlobalShortcutsBackend();
      final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async {},
          retryDelays: now,
          stableAfter: Duration.zero);
      await service.register();
      for (var i = 0; i < 6; i++) {
        backend.lost.add(null);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(backend.createSessionCalls, 7);
    });

    test('重新注册时用户取消：不再弹窗', () async {
      final backend = FakeGlobalShortcutsBackend();
      final service = PortalHotkeyService(
          backend: backend, onActivated: () async {}, retryDelays: now);
      await service.register();
      backend.bindError = const PortalUserCancelledException();
      backend.lost.add(null);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(backend.bindShortcutsCalls, 2);
    });
  });

  group('桌面没有分配按键 (Hyprland)', () {
    Future<HotkeyMode> mode(Map<String, String>? triggers) async {
      final backend = FakeGlobalShortcutsBackend()..triggers = triggers;
      final service =
          PortalHotkeyService(backend: backend, onActivated: () async {});
      await service.register();
      expect(service.isRegistered, isTrue, reason: '用户仍可在桌面配置里绑定');
      return service.mode;
    }

    test('按键说明全部为空时按手动模式显示', () async {
      expect(await mode({'a': '', 'b': ''}), HotkeyMode.system);
      expect(await mode({'a': 'Super+Z', 'b': ''}), HotkeyMode.portal);
      expect(await mode(null), HotkeyMode.portal, reason: '桌面没有说明');
      expect(await mode({}), HotkeyMode.portal);
    });

    test('从 BindShortcuts 的结果取按键说明', () {
      DBusStruct shortcut(String id, Map<String, DBusValue> info) =>
          DBusStruct([DBusString(id), DBusDict.stringVariant(info)]);
      expect(
          DBusGlobalShortcutsBackend.boundTriggers({
            'shortcuts': DBusArray(DBusSignature('(sa{sv})'), [
              shortcut('a', {'trigger_description': const DBusString('Super+Z')}),
              shortcut('b', {'trigger_description': const DBusString('')}),
              shortcut('c', {}),
            ])
          }),
          {'a': 'Super+Z', 'b': '', 'c': ''});
      expect(DBusGlobalShortcutsBackend.boundTriggers({}), isNull);
    });
  });

  group('PortalHotkeyService', () {
    group('能力探测与降级 (AC1/AC4)', () {
      test('接口可用且版本满足 → 注册成功', () async {
        final backend = FakeGlobalShortcutsBackend(version: 2);
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async {},
        );

        final result = await service.register();

        expect(result, PortalRegistrationResult.registered);
        expect(service.isRegistered, isTrue);
        expect(service.fallbackReason, isNull);
        expect(backend.createSessionCalls, 1);
        expect(backend.bindShortcutsCalls, 1);
      });

      test('接口不存在（getVersion 抛错）→ unsupported 降级', () async {
        final backend = FakeGlobalShortcutsBackend(
          versionError: Exception('org.freedesktop.DBus.Error.UnknownInterface'),
        );
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async {},
        );

        final result = await service.register();

        expect(result, PortalRegistrationResult.unsupported);
        expect(service.isRegistered, isFalse);
        expect(service.fallbackReason, isNotNull);
        expect(backend.createSessionCalls, 0); // 不应尝试建会话
      });

      test('版本过低 → unsupported 降级', () async {
        final backend = FakeGlobalShortcutsBackend(version: 0);
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async {},
          minVersion: 1,
        );

        final result = await service.register();

        expect(result, PortalRegistrationResult.unsupported);
        expect(service.fallbackReason, contains('版本过低'));
        expect(backend.createSessionCalls, 0);
      });
    });

    group('注册流程失败 (AC4)', () {
      test('CreateSession 失败 → failed 降级', () async {
        final backend = FakeGlobalShortcutsBackend(
          createError: Exception('create boom'),
        );
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async {},
        );

        final result = await service.register();

        expect(result, PortalRegistrationResult.failed);
        expect(service.isRegistered, isFalse);
        expect(service.fallbackReason, contains('Portal 注册失败'));
      });

      test('BindShortcuts 失败 → failed 降级并清理已开 session', () async {
        final backend = FakeGlobalShortcutsBackend(
          bindError: Exception('bind boom'),
        );
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async {},
        );

        final result = await service.register();

        expect(result, PortalRegistrationResult.failed);
        expect(service.isRegistered, isFalse);
        // 已开 session 必须被关闭，避免残留（AC7）
        expect(backend.closedSessions, contains(backend.sessionHandle));
      });

      test('用户取消绑定 → cancelled 降级，且不锁定可重试（决策 2A）', () async {
        final backend = FakeGlobalShortcutsBackend(
          bindError: const PortalUserCancelledException(),
        );
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async {},
        );

        final result = await service.register();

        expect(result, PortalRegistrationResult.cancelled);
        expect(service.isRegistered, isFalse);
        // 已开 session 必须被清理
        expect(backend.closedSessions, contains(backend.sessionHandle));

        // 取消不锁定 _registerAttempted：再次 register 应真正重新尝试
        backend.bindError = null;
        final retry = await service.register();
        expect(retry, PortalRegistrationResult.registered);
        expect(service.isRegistered, isTrue);
        expect(backend.createSessionCalls, 2); // 第二次确实重建了 session
      });

      test('非取消类失败会锁定，不再重试（避免 GNOME 反复弹窗）', () async {
        final backend = FakeGlobalShortcutsBackend(
          bindError: Exception('bind boom'),
        );
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async {},
        );

        expect(await service.register(), PortalRegistrationResult.failed);

        // 即便后续 backend 恢复，也不再重试（守卫锁定）
        backend.bindError = null;
        expect(await service.register(), PortalRegistrationResult.failed);
        expect(backend.createSessionCalls, 1); // 只尝试过一次
      });
    });

    group('BindShortcuts 参数 (AC1/2.2)', () {
      test('绑定使用稳定 id 与默认 Super+Z trigger（避开 WM 占用键）', () async {
        final backend = FakeGlobalShortcutsBackend();
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async {},
        );

        await service.register();

        final bound = backend.lastBoundShortcuts!;
        expect(bound, hasLength(3));
        expect(bound.first.id, HotkeyConstants.portalShortcutId);
        expect(bound.first.preferredTrigger, HotkeyConstants.portalDefaultTrigger);
        // ALT+space 与 GNOME activate-window-menu 冲突，默认键不得使用它
        expect(bound.first.preferredTrigger, isNot(equals('ALT+space')));
      });
    });

    group('润色/翻译快捷键', () {
      test('默认三项一次 BindShortcuts，翻译项没有 preferred_trigger', () async {
        final backend = FakeGlobalShortcutsBackend();
        final service = PortalHotkeyService(backend: backend);

        await service.register();

        expect(backend.bindShortcutsCalls, 1);
        final bound = backend.lastBoundShortcuts!;
        expect(bound.map((s) => s.id), [
          'toggle-voice-input',
          'polish-voice-input',
          'translate-voice-input',
        ]);
        expect(bound[0].preferredTrigger, HotkeyConstants.portalDefaultTrigger);
        expect(bound[1].preferredTrigger,
            HotkeyConstants.portalPolishDefaultTrigger);
        expect(bound[2].preferredTrigger, isNull);
      });

      test('Activated 按 shortcutId 只分发到对应回调', () async {
        final backend = FakeGlobalShortcutsBackend();
        final calls = <String>[];
        final service = PortalHotkeyService(
          backend: backend,
          shortcuts: [
            PortalShortcutSpec(
                id: HotkeyConstants.portalShortcutId,
                description: 'n',
                preferredTrigger: 'LOGO+z',
                onActivated: () async => calls.add('normal')),
            PortalShortcutSpec(
                id: HotkeyConstants.portalPolishShortcutId,
                description: 'p',
                onActivated: () async => calls.add('polish')),
            PortalShortcutSpec(
                id: HotkeyConstants.portalTranslateShortcutId,
                description: 't',
                onActivated: () async => calls.add('translate')),
          ],
        );
        await service.register();

        backend.emitActivated(
            backend.sessionHandle, HotkeyConstants.portalPolishShortcutId);
        await Future.delayed(Duration.zero);

        expect(calls, ['polish']);
        expect(backend.lastBoundShortcuts![1].preferredTrigger, isNull);
      });
    });

    group('Activated 信号处理 (AC2/AC6)', () {
      test('匹配的 session + id 触发回调', () async {
        final backend = FakeGlobalShortcutsBackend();
        var toggleCount = 0;
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async => toggleCount++,
        );
        await service.register();

        backend.emitActivated(
          backend.sessionHandle,
          HotkeyConstants.portalShortcutId,
        );
        await Future.delayed(Duration.zero);

        expect(toggleCount, 1);
      });

      test('不匹配的 session 不触发回调', () async {
        final backend = FakeGlobalShortcutsBackend();
        var toggleCount = 0;
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async => toggleCount++,
        );
        await service.register();

        backend.emitActivated(
          '/some/other/session',
          HotkeyConstants.portalShortcutId,
        );
        await Future.delayed(Duration.zero);

        expect(toggleCount, 0);
      });

      test('不匹配的 shortcut id 不触发回调', () async {
        final backend = FakeGlobalShortcutsBackend();
        var toggleCount = 0;
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async => toggleCount++,
        );
        await service.register();

        backend.emitActivated(backend.sessionHandle, 'some-other-shortcut');
        await Future.delayed(Duration.zero);

        expect(toggleCount, 0);
      });
    });

    group('单次运行禁止重复重绑 (AC3)', () {
      test('重复调用 register 不再重建 session', () async {
        final backend = FakeGlobalShortcutsBackend();
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async {},
        );

        final r1 = await service.register();
        final r2 = await service.register();

        expect(r1, PortalRegistrationResult.registered);
        expect(r2, PortalRegistrationResult.registered);
        expect(backend.createSessionCalls, 1); // 只建一次
        expect(backend.bindShortcutsCalls, 1); // 只绑一次
      });
    });

    group('dispose 清理 (AC7)', () {
      test('dispose 关闭 session 并释放连接', () async {
        final backend = FakeGlobalShortcutsBackend();
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async {},
        );
        await service.register();

        await service.dispose();

        expect(backend.closedSessions, contains(backend.sessionHandle));
        expect(backend.disposed, isTrue);
        expect(service.isRegistered, isFalse);
      });

      test('未注册时 dispose 仍安全释放连接', () async {
        final backend = FakeGlobalShortcutsBackend(
          versionError: Exception('unsupported'),
        );
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: () async {},
        );
        await service.register(); // 降级，无 session

        await service.dispose();

        expect(backend.closedSessions, isEmpty); // 无 session 可关
        expect(backend.disposed, isTrue);
      });
    });

    group('双触发路径防抖回归 (AC6)', () {
      // 系统快捷键命令 (SingleInstance.onCommand) 与 Portal Activated 信号
      // 都收敛到 HotkeyController.instance.toggle()——同一带重入防护
      // (_isProcessing) 的唯一入口。此测试建模该防护，验证两个触发源并发时
      // 不会双重执行，从而不产生状态机竞态。
      test('两个触发源经同一重入防护入口并发触发只生效一次', () async {
        // 复刻 HotkeyController._onHotkeyPressed 的 _isProcessing 防护语义
        var processing = false;
        var effectiveRuns = 0;
        Future<void> guardedToggle() async {
          if (processing) return; // 重入防护：上一操作进行中则忽略
          processing = true;
          try {
            effectiveRuns++;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          } finally {
            processing = false;
          }
        }

        final backend = FakeGlobalShortcutsBackend();
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: guardedToggle, // Portal 路径 → 共享入口
        );
        await service.register();

        // 并发：命令路径直接调用 + Portal Activated 几乎同时触发
        final commandPath = guardedToggle();
        backend.emitActivated(
          backend.sessionHandle,
          HotkeyConstants.portalShortcutId,
        );
        await Future.delayed(Duration.zero); // 让 Activated 派发到监听器
        await commandPath;

        // 重叠窗口内只应生效一次，第二个被 _isProcessing 挡下
        expect(effectiveRuns, 1);
      });

      test('两次串行触发（防护释放后）各自生效一次', () async {
        var processing = false;
        var effectiveRuns = 0;
        Future<void> guardedToggle() async {
          if (processing) return;
          processing = true;
          try {
            effectiveRuns++;
          } finally {
            processing = false;
          }
        }

        final backend = FakeGlobalShortcutsBackend();
        final service = PortalHotkeyService(
          backend: backend,
          onActivated: guardedToggle,
        );
        await service.register();

        // 第一次触发完成后再触发第二次（防护已释放）
        backend.emitActivated(
          backend.sessionHandle,
          HotkeyConstants.portalShortcutId,
        );
        await Future.delayed(const Duration(milliseconds: 5));
        backend.emitActivated(
          backend.sessionHandle,
          HotkeyConstants.portalShortcutId,
        );
        await Future.delayed(const Duration(milliseconds: 5));

        expect(effectiveRuns, 2);
      });
    });

    group('GNOME 48.0 假失败识别 (portal-gnome 上游 27511907)', () {
      const binding = PortalShortcutBinding(
        id: 'toggle-voice-input',
        description: 'Toggle Nextalk voice input',
      );

      /// 构造 portal Response results 里的 shortcuts 数组（(sa{sv}) 结构）
      DBusArray shortcutsArray(List<String> ids) => DBusArray(
            DBusSignature('(sa{sv})'),
            ids
                .map((id) => DBusStruct([
                      DBusString(id),
                      DBusDict.stringVariant(const {}),
                    ]))
                .toList(),
          );

      test('response=2 但 results 携带全部请求 id → 判为实际绑定成功', () {
        final results = <String, DBusValue>{
          'shortcuts': shortcutsArray(['toggle-voice-input']),
        };
        expect(
          DBusGlobalShortcutsBackend.shortcutsActuallyBound(
              results, const [binding]),
          isTrue,
        );
      });

      test('results 为空 vardict（真失败路径）→ 不误判', () {
        expect(
          DBusGlobalShortcutsBackend.shortcutsActuallyBound(
              const {}, const [binding]),
          isFalse,
        );
      });

      test('shortcuts 数组缺请求 id → 不误判', () {
        final results = <String, DBusValue>{
          'shortcuts': shortcutsArray(['other-shortcut']),
        };
        expect(
          DBusGlobalShortcutsBackend.shortcutsActuallyBound(
              results, const [binding]),
          isFalse,
        );
      });

      test('shortcuts 为空数组 → 不误判', () {
        final results = <String, DBusValue>{
          'shortcuts': shortcutsArray(const []),
        };
        expect(
          DBusGlobalShortcutsBackend.shortcutsActuallyBound(
              results, const [binding]),
          isFalse,
        );
      });
    });
  });
}
