#include "paste_clipboard.h"
#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif
#ifdef GDK_WINDOWING_WAYLAND
#include <gdk/gdkwayland.h>
#endif

#include <dlfcn.h>
#include <errno.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <sys/un.h>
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

static gboolean nextalk_lookup_pair(FlValue* args, const char* first,
                                    const char* second, int* a, int* b) {
  return args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP &&
         nextalk_lookup_int(args, first, a) &&
         nextalk_lookup_int(args, second, b);
}

constexpr char kMinimumKey[] = "nextalk-minimum-size";

// 设置窗口映射完成后，用户可以缩放，但不能比最小尺寸小
static gboolean nextalk_allow_resize(GtkWidget* window, GdkEvent* event,
                                     gpointer user_data) {
  g_autofree GdkGeometry* geometry = static_cast<GdkGeometry*>(
      g_object_steal_data(G_OBJECT(window), kMinimumKey));
  if (geometry != nullptr) {
    // 再请求一次当前大小：mutter 偶尔还记着映射前的圆点大小，收到新的限制时会按它
    // 把窗口缩成最小尺寸
    gdk_window_resize(gtk_widget_get_window(window), geometry->max_width,
                      geometry->max_height);
    gtk_window_set_geometry_hints(GTK_WINDOW(window), nullptr, geometry,
                                  GDK_HINT_MIN_SIZE);
  }
  return FALSE;
}

// 位置、大小和大小限制一起提交，中间不会出现只移动了的窗口。没有 x、y 时只改大小。
//
// 有 minWidth、minHeight 时用户可以缩放，但不能更小；没有时大小提示固定为当前大小，
// 用户不能缩放胶囊。不用 gtk_window_set_resizable(FALSE)：它的提示要到布局时才更新，
// 窗口管理器会先按旧大小移动，圆点会跳；圆点窗口也会变成 200 高。
static gboolean nextalk_set_bounds(GtkWindow* window, FlValue* args) {
  int x = 0, y = 0, width = 0, height = 0;
  if (!nextalk_lookup_pair(args, "width", "height", &width, &height) ||
      width <= 0 || height <= 0) {
    return FALSE;
  }
  const gboolean positioned = nextalk_lookup_pair(args, "x", "y", &x, &y);
  GdkGeometry geometry = {};
  geometry.max_width = width;
  geometry.max_height = height;
  const gboolean resizable =
      nextalk_lookup_pair(args, "minWidth", "minHeight", &geometry.min_width,
                          &geometry.min_height);
  gboolean fixed = !resizable;
  g_object_set_data(G_OBJECT(window), kMinimumKey, nullptr);
#ifdef GDK_WINDOWING_X11
  GdkWindow* native = gtk_widget_get_window(GTK_WIDGET(window));
  if (native != nullptr && GDK_IS_X11_WINDOW(native)) {
    // 先放开旧的限制，否则下面的请求会按旧大小处理
    GdkGeometry relaxed = {};
    relaxed.min_width = relaxed.min_height = 1;
    gdk_window_set_geometry_hints(native, &relaxed, GDK_HINT_MIN_SIZE);
    if (positioned) {
      gdk_window_move_resize(native, x, y, width, height);
    } else {
      gdk_window_resize(native, width, height);
    }
    if (resizable) {
      // 映射完成前先固定大小，由 nextalk_allow_resize 放开
      GdkGeometry* pending = g_new(GdkGeometry, 1);
      *pending = geometry;
      g_object_set_data_full(G_OBJECT(window), kMinimumKey, pending, g_free);
      fixed = TRUE;
    }
  }
#endif
  // 让 GTK 记住同样的几何，否则下次布局会改回去。插件的 setMinimumSize 只改 GDK
  // 窗口，布局时就被盖掉，所以最小尺寸也在这里设。
  // 原生 Wayland 的设置窗口不能先固定大小：限制的是含边框的总大小，内容会小一圈
  int hints = GDK_HINT_MIN_SIZE;
  if (fixed) {
    geometry.min_width = width;
    geometry.min_height = height;
    hints |= GDK_HINT_MAX_SIZE;
  }
  gtk_window_set_geometry_hints(window, nullptr, &geometry,
                                static_cast<GdkWindowHints>(hints));
  if (positioned) gtk_window_move(window, x, y);
  gtk_window_resize(window, width, height);
  return TRUE;
}

// 窗口内容左上角的屏幕坐标；原生 Wayland 没有全局坐标，返回空。
// gtk_window_get_position 在标题栏去掉后仍按旧的边框计算，不能用。
static FlValue* nextalk_get_position(GtkWindow* window) {
#ifdef GDK_WINDOWING_X11
  GdkWindow* native = gtk_widget_get_window(GTK_WIDGET(window));
  if (native != nullptr && GDK_IS_X11_WINDOW(native)) {
    gint x = 0, y = 0;
    gdk_window_get_origin(native, &x, &y);
    FlValue* position = fl_value_new_map();
    fl_value_set_string_take(position, "x", fl_value_new_int(x));
    fl_value_set_string_take(position, "y", fl_value_new_int(y));
    return position;
  }
#endif
  return fl_value_new_null();
}

// 语音窗口是否用 X11 后端。Wayland 后端的窗口一显示就拿走焦点，Dart 据此决定
// 上屏前要不要等焦点恢复
static gboolean nextalk_uses_x11(GtkWindow* window) {
#ifdef GDK_WINDOWING_X11
  GdkWindow* native = gtk_widget_get_window(GTK_WIDGET(window));
  return native != nullptr && GDK_IS_X11_WINDOW(native);
#else
  return FALSE;
#endif
}

// 按顺序给出几种字体，返回系统实际会用的那一种；找不到时返回空
static FlValue* nextalk_match_font_family(GtkWindow* window, FlValue* args) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_LIST) {
    return fl_value_new_null();
  }
  g_autoptr(GString) families = g_string_new(nullptr);
  for (size_t i = 0; i < fl_value_get_length(args); i++) {
    FlValue* family = fl_value_get_list_value(args, i);
    if (fl_value_get_type(family) != FL_VALUE_TYPE_STRING) continue;
    if (families->len > 0) g_string_append_c(families, ',');
    g_string_append(families, fl_value_get_string(family));
  }
  PangoFontDescription* wanted = pango_font_description_new();
  pango_font_description_set_family(wanted, families->str);
  g_autoptr(PangoFont) font = pango_context_load_font(
      gtk_widget_get_pango_context(GTK_WIDGET(window)), wanted);
  pango_font_description_free(wanted);
  if (font == nullptr) return fl_value_new_null();
  PangoFontDescription* found = pango_font_describe(font);
  const char* family = pango_font_description_get_family(found);
  FlValue* result =
      family != nullptr ? fl_value_new_string(family) : fl_value_new_null();
  pango_font_description_free(found);
  return result;
}

// 映射设置窗口或把它带到前面，并给它键盘焦点。没有几何参数时窗口已经打开，
// 不动用户调整过的位置和大小
static void nextalk_present(GtkWindow* window, FlValue* args) {
  const gboolean resized = nextalk_set_bounds(window, args);
  gtk_window_deiconify(window);
  gtk_widget_show(GTK_WIDGET(window));
#ifdef GDK_WINDOWING_WAYLAND
  GdkWindow* native = gtk_widget_get_window(GTK_WIDGET(window));
  if (resized && GDK_IS_WAYLAND_WINDOW(native)) {
    // 目标大小和上次关闭时一样时，GTK 不再向 GDK 请求，GDK 首次 configure 会用更早
    // 请求过的大小，用户调整过的大小就丢了，所以补发一次
    int wanted_width = 0, wanted_height = 0, width = 0, height = 0;
    nextalk_lookup_pair(args, "width", "height", &wanted_width, &wanted_height);
    gtk_window_get_size(window, &width, &height);
    if (width == wanted_width && height == wanted_height) {
      gdk_window_resize(native, gdk_window_get_width(native),
                        gdk_window_get_height(native));
    }
  }
#endif
  guint32 timestamp = gtk_get_current_event_time();
#ifdef GDK_WINDOWING_X11
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window));
  if (gdk_window != nullptr && GDK_IS_X11_WINDOW(gdk_window)) {
    timestamp = gdk_x11_get_server_time(gdk_window);
  }
#endif
  gtk_window_present_with_time(window, timestamp);
}

// 只让指定区域接收鼠标，透明空白处的点击落到下面的窗口。
// 参数为空或不完整时恢复整窗，避免按钮点不到。
static void nextalk_set_input_region(GtkWindow* window, FlValue* args) {
  cairo_rectangle_int_t rect = {0, 0, 0, 0};
  cairo_region_t* region = nullptr;
  if (nextalk_lookup_pair(args, "x", "y", &rect.x, &rect.y) &&
      nextalk_lookup_pair(args, "width", "height", &rect.width, &rect.height) &&
      rect.width > 0 && rect.height > 0) {
    region = cairo_region_create_rectangle(&rect);
  }
  gtk_widget_input_shape_combine_region(GTK_WIDGET(window), region);
  if (region != nullptr) cairo_region_destroy(region);
}

// 胶囊默认不抢焦点；配置表单需要显式允许键盘输入。
static void nextalk_handle_window_call(GtkWindow* window, FlMethodCall* call) {
  if (handle_paste_clipboard(call)) return;
  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(fl_method_call_get_name(call), "setConfigurationMode") == 0) {
    FlValue* args = fl_method_call_get_args(call);
    if (fl_value_get_type(args) == FL_VALUE_TYPE_BOOL) {
      const gboolean enabled = fl_value_get_bool(args);
      nextalk_cancel_attention(window);
      nextalk_set_input_region(window, nullptr);
      // 胶囊和设置窗口的大小限制不能留给对方
      g_object_set_data(G_OBJECT(window), kMinimumKey, nullptr);
      gtk_window_set_geometry_hints(window, nullptr, nullptr,
                                    static_cast<GdkWindowHints>(0));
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
    // 位置、大小和映射在同一轮主循环里提交，窗口一出现就在圆点的位置。
    nextalk_set_bounds(window, fl_method_call_get_args(call));
    // 不使用 gtk_window_present，也不通过会调用 present 的插件 restore 路径。
    gtk_window_deiconify(window);
    gtk_widget_show(GTK_WIDGET(window));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(fl_method_call_get_name(call), "showConfiguration") == 0) {
    nextalk_present(window, fl_method_call_get_args(call));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(fl_method_call_get_name(call), "setBounds") == 0) {
    if (nextalk_set_bounds(window, fl_method_call_get_args(call))) {
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    } else {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "bad_args", "setBounds needs width, height", nullptr));
    }
  } else if (g_strcmp0(fl_method_call_get_name(call), "getPosition") == 0) {
    g_autoptr(FlValue) position = nextalk_get_position(window);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(position));
  } else if (g_strcmp0(fl_method_call_get_name(call), "usesX11") == 0) {
    g_autoptr(FlValue) x11 = fl_value_new_bool(nextalk_uses_x11(window));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(x11));
  } else if (g_strcmp0(fl_method_call_get_name(call), "matchFontFamily") == 0) {
    g_autoptr(FlValue) family =
        nextalk_match_font_family(window, fl_method_call_get_args(call));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(family));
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
    nextalk_present(window, args);
    const guint id = g_timeout_add_full(G_PRIORITY_DEFAULT, 4000,
        nextalk_end_attention, g_object_ref(window), g_object_unref);
    g_object_set_data(G_OBJECT(window), "nextalk-attention", GUINT_TO_POINTER(id));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(call, response, nullptr);
}

struct NextalkWindowCall {
  GtkWindow* window;
  FlMethodCall* call;
};

static gboolean nextalk_run_window_call(gpointer data) {
  NextalkWindowCall* pending = static_cast<NextalkWindowCall*>(data);
  nextalk_handle_window_call(pending->window, pending->call);
  return G_SOURCE_REMOVE;
}

static void nextalk_free_window_call(gpointer data) {
  NextalkWindowCall* pending = static_cast<NextalkWindowCall*>(data);
  g_object_unref(pending->window);
  g_object_unref(pending->call);
  g_free(pending);
}

// 不能在这里直接处理。引擎成批取出任务再逐个执行，方法调用只是其中一个；
// gtk_widget_show 会同步分配大小，Flutter 3.32 的 FlView 此时无限等待新画面，
// 而光栅线程可能正等着同一批里排在后面的任务，两边互相等待，应用冻结。
// 放到主循环的下一轮，不在任何一批任务之内；同优先级按先后执行，顺序不变。
static void nextalk_window_method_call(FlMethodChannel* channel,
                                      FlMethodCall* call,
                                      gpointer user_data) {
  (void)channel;
  NextalkWindowCall* pending = g_new0(NextalkWindowCall, 1);
  pending->window = GTK_WINDOW(g_object_ref(user_data));
  pending->call = FL_METHOD_CALL(g_object_ref(call));
  g_idle_add_full(G_PRIORITY_HIGH, nextalk_run_window_call, pending,
                  nextalk_free_window_call);
}

// 最近一次通知 Dart 时每块屏的工作区
static gchar* notified_work_areas = nullptr;

static gchar* nextalk_work_areas() {
  GString* areas = g_string_new(nullptr);
  GdkDisplay* display = gdk_display_get_default();
  for (int i = 0; i < gdk_display_get_n_monitors(display); i++) {
    GdkRectangle area;
    gdk_monitor_get_workarea(gdk_display_get_monitor(display, i), &area);
    g_string_append_printf(areas, "%d,%d %dx%d;", area.x, area.y, area.width,
                           area.height);
  }
  return g_string_free(areas, FALSE);
}

// 显示器增减或改变布局：Dart 趁窗口隐藏重新算圆点的位置
static void nextalk_monitors_changed(FlMethodChannel* channel) {
  g_free(notified_work_areas);
  notified_work_areas = nextalk_work_areas();
  fl_method_channel_invoke_method(channel, "displaysChanged", nullptr, nullptr,
                                  nullptr, nullptr);
}

// 鼠标进入窗口。拖动窗口期间应用收不到鼠标事件，松开后会再进入一次，
// Dart 靠它知道拖动结束了
static gboolean nextalk_pointer_entered(FlMethodChannel* channel) {
  fl_method_channel_invoke_method(channel, "pointerEntered", nullptr, nullptr,
                                  nullptr, nullptr);
  return GDK_EVENT_PROPAGATE;
}

#ifdef GDK_WINDOWING_X11
static guint work_area_check = 0;

static gboolean nextalk_check_work_areas(gpointer channel) {
  work_area_check = 0;
  g_autofree gchar* areas = nextalk_work_areas();
  if (g_strcmp0(areas, notified_work_areas) != 0) {
    nextalk_monitors_changed(FL_METHOD_CHANNEL(channel));
  }
  return G_SOURCE_REMOVE;
}

// 工作区由窗口管理器写在根窗口的属性里，比 monitors-changed 晚 (实测 2 毫秒起，
// Dock 搬家慢时更久)。只按 monitors-changed 算，圆点下次会先出现在旧工作区的位置
static GdkFilterReturn nextalk_root_event(GdkXEvent* xevent, GdkEvent* event,
                                          gpointer channel) {
  const XEvent* native = static_cast<XEvent*>(xevent);
  if (native->type != PropertyNotify) return GDK_FILTER_CONTINUE;
  const char* name = gdk_x11_get_xatom_name(native->xproperty.atom);
  if (work_area_check == 0 && (g_strcmp0(name, "_NET_WORKAREA") == 0 ||
                               g_str_has_prefix(name, "_GTK_WORKAREAS"))) {
    // 一次更新会改好几个属性，合并成一次
    work_area_check = g_idle_add(nextalk_check_work_areas, channel);
  }
  return GDK_FILTER_CONTINUE;
}
#endif

// 这个进程会不会成为主实例。已有实例在运行时，它只转发命令；help、audio、--hide
// 等命令从不启动应用。命令和 socket 路径与 main.dart、single_instance.dart 一致
static gboolean nextalk_becomes_main_instance(char** arguments) {
  const char* command = arguments[0];
  if (command != nullptr && !g_str_has_prefix(command, "--toggle") &&
      g_strcmp0(command, "--show") != 0) {
    return FALSE;
  }
  const char* runtime_dir = g_getenv("XDG_RUNTIME_DIR");
  if (runtime_dir == nullptr || *runtime_dir == '\0') runtime_dir = "/tmp";
  struct sockaddr_un address = {};
  address.sun_family = AF_UNIX;
  g_snprintf(address.sun_path, sizeof(address.sun_path), "%s/nextalk.sock",
             runtime_dir);
  const int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
  if (fd < 0) return TRUE;
  // EAGAIN：有实例在监听，只是排队的连接满了
  const gboolean running =
      connect(fd, reinterpret_cast<struct sockaddr*>(&address),
              sizeof(address)) == 0 ||
      errno == EAGAIN;
  close(fd);
  return !running;
}

// main.dart 也看这个变量。探测到已有实例或不启动应用的命令时设置。已有实例恰好在
// 探测之后退出时，这个进程会接替它：main.dart 恢复写日志，变量仍会传给子进程，
// 它们不看它。不在那时清除：引擎的线程已经在运行，改环境变量不安全
constexpr char kNoStartupLog[] = "NEXTALK_NO_STARTUP_LOG";

// 启动阶段写进 Dart 用的同一个诊断日志。Dart 开始运行之前卡住时，只有这里有记录
static void nextalk_log_startup(const char* stage) {
  if (g_getenv(kNoStartupLog) != nullptr) return;
  g_autofree gchar* dir =
      g_build_filename(g_get_user_data_dir(), "nextalk", "logs", nullptr);
  const auto* level = g_getenv("NEXTALK_LOG_LEVEL");
  if (level && (!g_ascii_strcasecmp(level, "WARN") ||
                !g_ascii_strcasecmp(level, "ERROR") ||
                !g_ascii_strcasecmp(level, "FATAL"))) return;
  if (g_mkdir_with_parents(dir, 0700) != 0 ||
      g_file_test(dir, G_FILE_TEST_IS_SYMLINK)) return;
  g_autofree gchar* path = g_build_filename(dir, "diagnostic.log", nullptr);
  const int fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
  if (fd < 0) return;
  FILE* log = fdopen(fd, "a");
  if (!log) {
    close(fd);
    return;
  }
  g_autoptr(GDateTime) now = g_date_time_new_now_local();
  g_autofree gchar* time = g_date_time_format(now, "%Y-%m-%dT%H:%M:%S");
  fprintf(log, "[%s.%06d] [INFO] [startup] 进程 %d：%s\n", time,
          g_date_time_get_microsecond(now), getpid(), stage);
  fclose(log);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  nextalk_log_startup("GTK 就绪，创建窗口和引擎");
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
  g_signal_connect(window, "map-event", G_CALLBACK(nextalk_allow_resize),
                   nullptr);
  g_signal_connect_object(screen, "monitors-changed",
                          G_CALLBACK(nextalk_monitors_changed), window_channel,
                          G_CONNECT_SWAPPED);
  g_signal_connect_object(window, "enter-notify-event",
                          G_CALLBACK(nextalk_pointer_entered), window_channel,
                          G_CONNECT_SWAPPED);
#ifdef GDK_WINDOWING_X11
  if (GDK_IS_X11_SCREEN(screen)) {
    GdkWindow* root = gdk_screen_get_root_window(screen);
    gdk_window_set_events(root, static_cast<GdkEventMask>(
        gdk_window_get_events(root) | GDK_PROPERTY_CHANGE_MASK));
    gdk_window_add_filter(root, nextalk_root_event,
                          g_object_ref(window_channel));
  }
#endif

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
  nextalk_log_startup("窗口和引擎已创建，进入主循环");
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application, gchar*** arguments, int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);
  if (!nextalk_becomes_main_instance(self->dart_entrypoint_arguments)) {
    g_setenv(kNoStartupLog, "1", TRUE);
  }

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
