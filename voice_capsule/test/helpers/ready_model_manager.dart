import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/services/model_manager.dart';

/// 胶囊状态测试从引擎就绪开始，不读取开发机上已下载的模型。
class ReadyModelManager extends ModelManager {
  @override
  bool isEngineReady(EngineType engineType) => true;
}
