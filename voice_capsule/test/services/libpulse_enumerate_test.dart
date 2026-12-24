import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/ffi/libpulse_ffi.dart';

/// 音频服务报错时，枚举要立即结束，不能一直等
void main() {
  // 假的 libpulse：fail 指定哪一步出错；真的 mainloop 没有事件时会一直阻塞，
  // 这里记下次数
  const source = r'''
#include <stdint.h>
typedef struct { const char *name; uint32_t index; const char *description; char rest[400]; } info;
typedef void (*callback)(void *, const info *, int, void *);
static int x, fail, blocked;
static callback sink, src;
void set_fail(int f) { fail = f; blocked = 0; sink = src = 0; }
int get_blocked(void) { return blocked; }
void *pa_mainloop_new(void) { return &x; }
void pa_mainloop_free(void *m) {}
void *pa_mainloop_get_api(void *m) { return &x; }
void *pa_context_new(void *a, const char *n) { return &x; }
void pa_context_unref(void *c) {}
int pa_context_connect(void *c, const char *s, int f, void *a) { return 0; }
void pa_context_disconnect(void *c) {}
int pa_context_get_state(void *c) { return 4; }
void pa_context_set_state_callback(void *c, void *f, void *u) {}
void *pa_context_get_sink_info_list(void *c, callback f, void *u) {
  if (fail == 3) return 0;
  sink = f;
  return &x;
}
void *pa_context_get_source_info_list(void *c, callback f, void *u) {
  if (fail == 4) return 0;
  src = f;
  return &x;
}
void pa_operation_unref(void *o) {}
int pa_operation_get_state(void *o) { return 0; }
int pa_mainloop_iterate(void *m, int block, int *r) {
  if (sink) { callback f = sink; sink = 0; f(&x, 0, fail == 1 ? -1 : 1, 0); return 1; }
  if (src) {
    callback f = src; src = 0;
    info mic = {"mic", 1, "Mic"};
    f(&x, &mic, 0, 0);
    f(&x, 0, fail == 2 ? -1 : 1, 0);
    return 1;
  }
  blocked++;
  return 0;
}
''';

  test('查询输出或输入设备失败时不再等待', () {
    final dir = Directory.systemTemp.createTempSync('nextalk_pulse_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final c = File('${dir.path}/p.c')..writeAsStringSync(source);
    final path = '${dir.path}/libfake-pulse.so';
    final built = Process.runSync('cc', ['-shared', '-fPIC', '-w', '-o', path, c.path]);
    expect(built.exitCode, 0, reason: '${built.stderr}');
    final names = LibPulseBindings.libraryNames;
    LibPulseBindings.libraryNames = [path];
    addTearDown(() => LibPulseBindings.libraryNames = names);
    final lib = DynamicLibrary.open(path);
    final setFail =
        lib.lookupFunction<Void Function(Int32), void Function(int)>('set_fail');
    final blocked =
        lib.lookupFunction<Int32 Function(), int Function()>('get_blocked');

    for (final (fail, reason, found) in [
      (0, '正常', true),
      (1, '查询输出设备报错', true),
      (2, '查询输入设备报错', false),
      (3, '查询输出设备发不出去', true),
      (4, '查询输入设备发不出去', false),
    ]) {
      setFail(fail);
      final devices = PulseDeviceEnumerator().enumerate();
      expect(devices?.map((d) => d.name), found ? ['mic'] : null, reason: reason);
      // 第一次是等连接就绪
      expect(blocked(), lessThanOrEqualTo(1), reason: reason);
    }
  });
}
