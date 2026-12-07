#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif
#ifdef GDK_WINDOWING_WAYLAND
#include <gdk/gdkwayland.h>
#endif

#include <dlfcn.h>
#include <unistd.h>

#include "engine_liveness.h"
#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// ============================================
// NEXTALK: Dart engine 死亡看门狗
// ============================================
// 要解决的故障 (2026-08-18 实测): Dart engine 死掉后 GTK 主循环仍在 do_poll,
// 进程变成空壳却继续持有 $XDG_RUNTIME_DIR/nextalk.sock 的 LISTEN。内核照常
// 接受连接并塞进 backlog, 于是 nextalk-toggle 的 write 全部"成功", 快捷键
// 彻底失效且永不自愈 —— 当时 18 次按键全堆在 accept 队列里 (Recv-Q=18)。
// socket 的生命周期必须跟 Dart isolate 一致: isolate 没了, 进程就得退出,
// 让 fd 随进程释放, 下一次按键才能冷启动出一个健康实例。
//
// 为什么靠扫线程名而不是 embedder 回调: Flutter Linux 的公开头文件
// (fl_engine.h / fl_view.h) 压根没有 engine shutdown 通知 —— 没有信号也没有
// 回调; embedder C API 里的 shutdown_dart_vm_when_done 在 FlDartProject 这层
// 拿不到。Dart 侧心跳同样不行: 本次崩溃就发生在 ASR 引擎初始化期间, 那时
// 心跳还没建立, 恰好落在盲区里。而 io.flutter.* 线程从 engine 启动即存在,
// 覆盖包括初始化早期在内的整个生命周期。
//
// 判定逻辑与状态机在 engine_liveness.c, 便于脱离 GTK 单元测试。
// 无状态判定不依赖"曾经见过 UI 线程", 所以首轮什么时候查都不影响正确性;
// 连续 3 轮(≈3 秒)确认只为避开启动时 raster 已建、ui 未建的瞬时窗口。
static const guint kWatchdogIntervalMs = 1000;
static const int kRoundsBeforeDead = 3;

static gboolean watch_engine_liveness(gpointer user_data) {
  NextalkEngineWatchdog* watchdog =
      static_cast<NextalkEngineWatchdog*>(user_data);

  if (!nextalk_watchdog_observe(
          watchdog, nextalk_probe_engine_state("/proc/self/task"))) {
    return G_SOURCE_CONTINUE;
  }

  // 留证: engine 猝死时 Dart 已跑不了代码, diagnostic.log 只会停在最后一条
  // 业务日志; 而 UI 线程是干净退出(进程没吃到任何信号), 也不会有 coredump。
  // 这份现场是事后定位根因唯一的一手证据。
  g_autofree gchar* report_path =
      g_build_filename(g_get_user_data_dir(), "nextalk", "logs",
                       "engine-death.log", nullptr);
  nextalk_write_death_report(report_path, "/proc/self/task");

  g_warning(
      "[nextalk] Dart engine 已死 (io.flutter.ui 线程消失), 现场已写入 %s, "
      "主动退出进程以释放单实例 socket —— 否则空壳会占着 socket 让快捷键永久失效",
      report_path);
  // 用 _exit 而不是 g_application_quit: 此刻 Dart 侧已无法参与清理, 走正常
  // 退出流程可能卡在等 engine 响应上, 反而留下我们要消灭的空壳。
  // socket 文件残留无害: 下次启动 tryBecomeMainInstance 连不上就会删掉重建。
  _exit(70);  // EX_SOFTWARE: 区别于用户主动退出的 0
  return G_SOURCE_REMOVE;
}

// 让 Dart UI isolate 跑在独立的 io.flutter.ui 线程上
//
// 新版 Flutter (3.3x+) 在 Linux 上默认把 UI isolate 合并到 GTK 主线程
// (FL_UI_THREAD_POLICY_DEFAULT → RUN_ON_PLATFORM_THREAD)，于是 io.flutter.ui
// 线程根本不存在，上面的看门狗会把健康的应用误判为"空壳"，启动约 3 秒就
// _exit(70) (2026-09 实测: 本地升级 Flutter 后 flutter run 必现)。
// 同时合并线程会让 ASR 解码与 GTK 事件处理抢同一个线程。
//
// 为什么用 dlsym 而不是直接调用: 旧版 Flutter 没有该 API，而 Flutter 头文件
// 在构建期才生成，CMake 配置期无法可靠探测。运行时查找对新旧版本都安全：
// 旧版本来就是独立 UI 线程，查不到直接跳过即可。
static void nextalk_use_separate_ui_thread(FlDartProject* project) {
  using SetPolicyFn = void (*)(FlDartProject*, int);
  auto set_policy = reinterpret_cast<SetPolicyFn>(
      dlsym(RTLD_DEFAULT, "fl_dart_project_set_ui_thread_policy"));
  if (set_policy == nullptr) {
    return;
  }
  // FL_UI_THREAD_POLICY_RUN_ON_SEPARATE_THREAD (公开 ABI 枚举的第 3 项)
  constexpr int kRunOnSeparateThread = 2;
  set_policy(project, kRunOnSeparateThread);
}

// 用户主动请求录音却被设置阻挡时，短暂抬高设置窗口。
// 不永久置顶；重复按键重新计时，切回胶囊时取消旧计时器。
static void nextalk_cancel_attention(GtkWindow* window) {
  const guint id = GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(window), "nextalk-attention"));
  if (id != 0) {
    g_object_set_data(G_OBJECT(window), "nextalk-attention", nullptr);
    g_source_remove(id);
  }
}

static gboolean nextalk_end_attention(gpointer data) {
  GtkWindow* window = GTK_WINDOW(data);
  g_object_set_data(G_OBJECT(window), "nextalk-attention", nullptr);
  if (gtk_window_get_decorated(window)) gtk_window_set_keep_above(window, FALSE);
  return G_SOURCE_REMOVE;
}

// 每次映射胶囊前清除普通设置窗口留下的激活状态。
static void nextalk_prepare_capsule(GtkWindow* window) {
  nextalk_cancel_attention(window);
  gtk_window_set_accept_focus(window, FALSE);
  gtk_window_set_focus_on_map(window, FALSE);
  gtk_window_set_startup_id(window, "");
  GdkWindow* native = gtk_widget_get_window(GTK_WIDGET(window));
  if (native != nullptr) {
    gdk_window_set_accept_focus(native, FALSE);
    gdk_window_set_focus_on_map(native, FALSE);
#ifdef GDK_WINDOWING_X11
    if (GDK_IS_X11_WINDOW(native)) {
      // _NET_WM_USER_TIME=0 明确要求窗口管理器不要在映射时授予焦点。
      gdk_x11_window_set_user_time(native, 0);
    }
#endif
  }
}

static gboolean nextalk_lookup_int(FlValue* map, const char* key, int* out) {
  FlValue* value = fl_value_lookup_string(map, key);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_INT) {
    return FALSE;
  }
  *out = static_cast<int>(fl_value_get_int(value));
  return TRUE;
}

static gboolean nextalk_lookup_rect(FlValue* args, cairo_rectangle_int_t* rect) {
  return args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP &&
         nextalk_lookup_int(args, "x", &rect->x) &&
         nextalk_lookup_int(args, "y", &rect->y) &&
         nextalk_lookup_int(args, "width", &rect->width) &&
         nextalk_lookup_int(args, "height", &rect->height) &&
         rect->width > 0 && rect->height > 0;
}

// 位置和大小放在一个请求里提交，中间不会出现只移动了的窗口。
static void nextalk_set_bounds(GtkWindow* window,
                               const cairo_rectangle_int_t* rect) {
  GdkWindow* native = gtk_widget_get_window(GTK_WIDGET(window));
  if (native != nullptr) {
    gdk_window_move_resize(native, rect->x, rect->y, rect->width, rect->height);
  }
  // 让 GTK 记住同样的几何，否则下次布局会改回去
  gtk_window_move(window, rect->x, rect->y);
  gtk_window_resize(window, rect->width, rect->height);
}

// 只让指定区域接收鼠标，透明空白处的点击落到下面的窗口。
// 参数为空或不完整时恢复整窗，避免按钮点不到。
static void nextalk_set_input_region(GtkWindow* window, FlValue* args) {
  cairo_rectangle_int_t rect = {0, 0, 0, 0};
  cairo_region_t* region = nullptr;
  if (nextalk_lookup_rect(args, &rect)) {
    region = cairo_region_create_rectangle(&rect);
  }
  gtk_widget_input_shape_combine_region(GTK_WIDGET(window), region);
  if (region != nullptr) cairo_region_destroy(region);
}

// 胶囊默认不抢焦点；配置表单需要显式允许键盘输入。
static void nextalk_window_method_call(FlMethodChannel* channel,
                                      FlMethodCall* call,
                                      gpointer user_data) {
  (void)channel;
  GtkWindow* window = GTK_WINDOW(user_data);
  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(fl_method_call_get_name(call), "setConfigurationMode") == 0) {
    FlValue* args = fl_method_call_get_args(call);
    if (fl_value_get_type(args) == FL_VALUE_TYPE_BOOL) {
      const gboolean enabled = fl_value_get_bool(args);
      nextalk_cancel_attention(window);
      nextalk_set_input_region(window, nullptr);
      gtk_window_set_decorated(window, enabled);
      gtk_window_set_type_hint(window, enabled ? GDK_WINDOW_TYPE_HINT_NORMAL
                                               : GDK_WINDOW_TYPE_HINT_UTILITY);
      gtk_window_set_skip_taskbar_hint(window, !enabled);
      gtk_window_set_skip_pager_hint(window, !enabled);
      gtk_window_set_keep_above(window, !enabled);
      gtk_widget_set_app_paintable(GTK_WIDGET(window), !enabled);
      GtkWidget* child = gtk_bin_get_child(GTK_BIN(window));
      if (FL_IS_VIEW(child)) {
        GdkRGBA color = {0.102, 0.102, 0.102, enabled ? 1.0 : 0.0};
        fl_view_set_background_color(FL_VIEW(child), &color);
      }
      gtk_window_set_accept_focus(window, enabled);
      gtk_window_set_focus_on_map(window, enabled);
      if (!enabled) nextalk_prepare_capsule(window);
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    } else {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "invalid_argument", "Expected boolean", nullptr));
    }
  } else if (g_strcmp0(fl_method_call_get_name(call), "showCapsule") == 0) {
    nextalk_prepare_capsule(window);
    // 不使用 gtk_window_present，也不通过会调用 present 的插件 restore 路径。
    gtk_window_deiconify(window);
    gtk_widget_show(GTK_WIDGET(window));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(fl_method_call_get_name(call), "setBounds") == 0) {
    cairo_rectangle_int_t rect = {0, 0, 0, 0};
    if (nextalk_lookup_rect(fl_method_call_get_args(call), &rect)) {
      nextalk_set_bounds(window, &rect);
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    } else {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "bad_args", "setBounds needs x, y, width, height", nullptr));
    }
  } else if (g_strcmp0(fl_method_call_get_name(call), "setInputRegion") == 0) {
    nextalk_set_input_region(window, fl_method_call_get_args(call));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(fl_method_call_get_name(call), "presentConfigurationAttention") == 0) {
    FlValue* args = fl_method_call_get_args(call);
    FlValue* token = fl_value_get_type(args) == FL_VALUE_TYPE_MAP
        ? fl_value_lookup_string(args, "activationToken") : nullptr;
    if (token != nullptr && fl_value_get_type(token) == FL_VALUE_TYPE_STRING) {
      gtk_window_set_startup_id(window, fl_value_get_string(token));
    }
    nextalk_cancel_attention(window);
    gtk_window_set_keep_above(window, TRUE);
    gtk_window_deiconify(window);
    gtk_widget_show(GTK_WIDGET(window));
    guint32 timestamp = gtk_get_current_event_time();
#ifdef GDK_WINDOWING_X11
    GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window));
    if (gdk_window != nullptr && GDK_IS_X11_WINDOW(gdk_window)) {
      timestamp = gdk_x11_get_server_time(gdk_window);
    }
#endif
    gtk_window_present_with_time(window, timestamp);
    const guint id = g_timeout_add_full(G_PRIORITY_DEFAULT, 4000,
        nextalk_end_attention, g_object_ref(window), g_object_unref);
    g_object_set_data(G_OBJECT(window), "nextalk-attention", GUINT_TO_POINTER(id));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(call, response, nullptr);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // ============================================
  // NEXTALK: Transparent Capsule Window Configuration
  // ⚠️ CRITICAL: All transparency config MUST happen BEFORE fl_view_new()
  // ============================================

  // 设置无边框窗口
  gtk_window_set_decorated(window, FALSE);

  // 设置窗口类型为 UTILITY (在所有平台上统一使用)
  gtk_window_set_type_hint(window, GDK_WINDOW_TYPE_HINT_UTILITY);

  // ⚠️ 关键：不在任务栏/Dock 显示图标
  gtk_window_set_skip_taskbar_hint(window, TRUE);
  gtk_window_set_skip_pager_hint(window, TRUE);

  // ⚠️ 关键：禁止接受焦点 - 防止抢占其他应用的输入焦点
  gtk_window_set_accept_focus(window, FALSE);
  gtk_window_set_focus_on_map(window, FALSE);

  // 透明化设置
  GdkScreen* screen = gtk_window_get_screen(window);
  GdkVisual* visual = gdk_screen_get_rgba_visual(screen);
  if (visual != nullptr && gdk_screen_is_composited(screen)) {
    gtk_widget_set_visual(GTK_WIDGET(window), visual);
  }
  gtk_widget_set_app_paintable(GTK_WIDGET(window), TRUE);

  // 设置窗口大小
  gtk_window_set_default_size(window, 400, 120);

  // ============================================
  // END: Transparency configuration
  // ============================================

  // 创建 Flutter 项目和视图
  g_autoptr(FlDartProject) project = fl_dart_project_new();
  nextalk_use_separate_ui_thread(project);
  fl_dart_project_set_dart_entrypoint_arguments(project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // ⚠️ 关键修复: 设置 FlView 背景透明 (Flutter 官方修复方案)
  GdkRGBA background_color = {0.0, 0.0, 0.0, 0.0};
  fl_view_set_background_color(view, &background_color);

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  g_autoptr(FlStandardMethodCodec) window_codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) window_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "nextalk/window", FL_METHOD_CODEC(window_codec));
  fl_method_channel_set_method_call_handler(window_channel,
      nextalk_window_method_call, g_object_ref(window), g_object_unref);

  // 实现视图以启动 Flutter，但不要映射顶层窗口，避免首帧胶囊闪现。
  gtk_widget_realize(GTK_WIDGET(window));
  gtk_widget_show(GTK_WIDGET(view));
  gtk_widget_realize(GTK_WIDGET(view));
#ifdef GDK_WINDOWING_X11
  // 卡片窗口向上放大时，X 服务器默认把旧画面留在窗口左上角，圆点会在
  // 错误的一端闪一下。让旧画面停在屏幕上原来的位置。
  GdkWindow* native = gtk_widget_get_window(GTK_WIDGET(window));
  if (GDK_IS_X11_WINDOW(native)) {
    XSetWindowAttributes attributes;
    attributes.bit_gravity = StaticGravity;
    XChangeWindowAttributes(GDK_WINDOW_XDISPLAY(native), GDK_WINDOW_XID(native),
                            CWBitGravity, &attributes);
  }
#endif
  // 没有映射过的窗口只有 1x1。先分配真实大小，界面才能在隐藏时预画，
  // 首次显示也不用等新尺寸的画面。
  GtkAllocation allocation = {0, 0, 400, 120};
  gtk_widget_size_allocate(GTK_WIDGET(window), &allocation);

  // NEXTALK: 启动 engine 死亡看门狗 (详见文件顶部说明)。
  // 状态随进程存活, 故意不释放。
  NextalkEngineWatchdog* watchdog = g_new0(NextalkEngineWatchdog, 1);
  nextalk_watchdog_init(watchdog, kRoundsBeforeDead);
  g_timeout_add(kWatchdogIntervalMs, watch_engine_liveness, watchdog);
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application, gchar*** arguments, int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
     g_warning("Failed to register: %s", error->message);
     *exit_status = 1;
     return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line = my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID,
                                     "flags", G_APPLICATION_NON_UNIQUE,
                                     nullptr));
}
