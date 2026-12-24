import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/window_constants.dart';

/// Story 3-1: WindowService 单元测试
///
/// 注意: WindowService 的核心功能依赖 window_manager 原生插件，
/// 只能在 Linux 环境下进行集成测试。
/// 这里测试可独立验证的部分：常量值和持久化逻辑。
void main() {
  group('WindowConstants', () {
    test('should have correct window dimensions', () {
      expect(WindowConstants.windowWidth, 400.0);
      expect(WindowConstants.windowHeight, 120.0); // 基础高度
    });

    test('should have correct SharedPreferences keys with prefix', () {
      // 确保键名使用 nextalk_ 前缀避免冲突
      expect(WindowConstants.positionXKey, startsWith('nextalk_'));
      expect(WindowConstants.positionYKey, startsWith('nextalk_'));
      expect(WindowConstants.positionXKey, 'nextalk_window_x');
      expect(WindowConstants.positionYKey, 'nextalk_window_y');
    });
  });

  group('WindowPosition Persistence Logic', () {
    test('should validate position bounds using WindowConstants', () async {
      // 使用 WindowConstants.isValidPosition 方法进行测试
      // 不传 workAreas 时退回兜底矩形粗判:
      // 有效范围: x in [positionMinX, positionMaxX), y in [positionMinY, positionMaxY)
      // 兜底矩形正负对称且覆盖多屏总跨度，因此 -1000 / 5000 这类多屏合法坐标
      // 都算有效；按真实工作区判定的用例见 test/constants/window_position_test.dart

      // (0,0) 是 Wayland 原生后端的伪值签名，一律判为无效遗留值
      expect(WindowConstants.isValidPosition(0, 0), false);

      // 有效位置
      expect(WindowConstants.isValidPosition(100, 200), true);
      expect(
          WindowConstants.isValidPosition(WindowConstants.positionMinX + 1,
              WindowConstants.positionMinY + 1),
          true);
      expect(
          WindowConstants.isValidPosition(WindowConstants.positionMaxX - 1,
              WindowConstants.positionMaxY - 1),
          true);
      // 副屏在主屏左侧的合法负坐标
      expect(WindowConstants.isValidPosition(-1000, 0), true);
      expect(WindowConstants.isValidPosition(0, 5000), true);

      // 无效位置 (超出兜底矩形)
      expect(
          WindowConstants.isValidPosition(WindowConstants.positionMinX - 1, 0),
          false);
      expect(WindowConstants.isValidPosition(WindowConstants.positionMaxX, 0),
          false);
      expect(
          WindowConstants.isValidPosition(0, WindowConstants.positionMinY - 1),
          false);
      expect(WindowConstants.isValidPosition(0, WindowConstants.positionMaxY),
          false);
      // 非有限值
      expect(WindowConstants.isValidPosition(double.nan, 0), false);
    });
  });
}
