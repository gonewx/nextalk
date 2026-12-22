// 短生命周期的输入工具。与 GTK 分开连接，避免阻塞 UI 或改变 GTK
// 的键盘映射缓存。
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/XTest.h>
#include <X11/keysym.h>
#include <algorithm>
#include <atspi/atspi.h>
#include <csignal>
#include <iostream>
#include <map>
#include <poll.h>
#include <string>
#include <unistd.h>
#include <vector>

namespace {
// 0 成功，2 未发送，3 可能已部分发送。绝不把识别文本放进命令行。
// 4 只用于活动窗口查询，表示候选不唯一。
constexpr int skipped = 2, uncertain = 3, ambiguous = 4;
bool failed = false;
volatile std::sig_atomic_t cancelled = 0;
int onError(Display *, XErrorEvent *) {
  failed = true;
  return 0;
}

std::string focus(Display *d) {
  Window w;
  int revert;
  XGetInputFocus(d, &w, &revert);
  if (w == None || w == PointerRoot || w == DefaultRootWindow(d))
    return {};
  const auto id = std::to_string(w);
  for (int depth = 0; depth < 16 && w != DefaultRootWindow(d); ++depth) {
    XClassHint hint{};
    if (XGetClassHint(d, w, &hint)) {
      std::string name = hint.res_class ? hint.res_class : "";
      XFree(hint.res_name);
      XFree(hint.res_class);
      if (!name.empty())
        return id + ":" + name;
    }
    Window root, parent, *children = nullptr;
    unsigned count;
    if (!XQueryTree(d, w, &root, &parent, &children, &count))
      break;
    XFree(children);
    w = parent;
  }
  return {};
}

} // namespace

int waylandPaste(bool terminal, const std::string &target);
int offerClipboard();

// Wayland 没有通用活动窗口查询。只接受可访问性树中明确活动的顶层窗口。
// 只读进程和对象标识，不读取标题或输入内容。
int accessibleFocus(const std::string *expected = nullptr) {
  if (atspi_init() != 0)
    return skipped;
  atspi_set_timeout(100, 150);
  auto *desktop = atspi_get_desktop(0);
  if (!desktop)
    return skipped;
  std::string target;
  const int count = atspi_accessible_get_child_count(desktop, nullptr);
  for (int i = 0; i < count; ++i) {
    auto *app = atspi_accessible_get_child_at_index(desktop, i, nullptr);
    if (!app)
      continue;
    int n = atspi_accessible_get_child_count(app, nullptr);
    for (int j = 0; j < n; ++j) {
      auto *window = atspi_accessible_get_child_at_index(app, j, nullptr);
      if (!window)
        continue;
      auto *state = atspi_accessible_get_state_set(window);
      if (state && atspi_state_set_contains(state, ATSPI_STATE_ACTIVE) &&
          atspi_state_set_contains(state, ATSPI_STATE_SHOWING)) {
        g_autofree char *name = atspi_accessible_get_name(app, nullptr);
        // GNOME Shell 的舞台始终标为活动窗口，与前台 GtkFrame 并存。
        // 只排除舞台，不忽略对话框或其他应用。候选不唯一时放弃模拟。
        const bool stage =
            g_strcmp0(name, "gnome-shell") == 0 &&
            atspi_accessible_get_role(window, nullptr) == ATSPI_ROLE_WINDOW;
        if (!stage) {
          auto pid = atspi_accessible_get_process_id(app, nullptr);
          if (!target.empty())
            return ambiguous;
          if (!name || !pid || !ATSPI_OBJECT(window)->path)
            return skipped;
          target =
              std::to_string(pid) + ATSPI_OBJECT(window)->path + ":" + name;
        }
      }
      g_clear_object(&state);
      g_object_unref(window);
    }
    g_object_unref(app);
  }
  if (target.empty())
    return skipped;
  if (expected) return *expected == target ? 0 : skipped;
  std::cout << target;
  return 0;
}

namespace {
bool ready(Display *d, const std::string &target) {
  Window root, child;
  int x, y, a, b;
  unsigned mask;
  return !cancelled && focus(d) == target && !failed &&
         XQueryPointer(d, DefaultRootWindow(d), &root, &child, &x, &y, &a, &b,
                       &mask) &&
         !(mask & (ShiftMask | ControlMask | Mod1Mask | Mod4Mask | Mod5Mask));
}

int paste(Display *d, const std::string &target, bool terminal) {
  const auto ctrl = XKeysymToKeycode(d, XK_Control_L);
  const auto shift = XKeysymToKeycode(d, XK_Shift_L);
  const auto v = XKeysymToKeycode(d, XK_v);
  if (!ctrl || !shift || !v || !ready(d, target))
    return skipped;
  std::vector<KeyCode> keys{ctrl};
  if (terminal)
    keys.push_back(shift);
  keys.push_back(v);
  // 同一批请求中按反序释放，包括发送失败的情况。
  for (auto key : keys)
    if (!XTestFakeKeyEvent(d, key, True, 0))
      failed = true;
  for (auto i = keys.rbegin(); i != keys.rend(); ++i)
    if (!XTestFakeKeyEvent(d, *i, False, 0))
      failed = true;
  XSync(d, False);
  return failed ? uncertain : 0;
}

// 限制为一次映射能容纳的短文本。仅使用整行为空的键位，恢复前检查所有权。
struct Mapping {
  Display *display;
  std::map<KeySym, int> codes;
  ~Mapping() {
    for (const auto &pair : codes) {
      int size;
      auto *row = XGetKeyboardMapping(display, pair.second, 1, &size);
      if (row && row[0] == pair.first &&
          std::all_of(row, row + size,
                      [&](KeySym v) { return !v || v == pair.first; })) {
        std::vector<KeySym> empty(size, NoSymbol);
        XChangeKeyboardMapping(display, pair.second, size, empty.data(), 1);
      }
      XFree(row);
    }
    XSync(display, False);
  }
};

int unicode(Display *d, const std::string &target) {
  std::signal(SIGTERM, [](int) { cancelled = 1; });
  std::string text((std::istreambuf_iterator<char>(std::cin)), {});
  if (text.empty() || text.size() > 256 ||
      !g_utf8_validate(text.data(), text.size(), nullptr))
    return skipped;
  int first, last, width;
  XDisplayKeycodes(d, &first, &last);
  auto *map = XGetKeyboardMapping(d, first, last - first + 1, &width);
  if (!map)
    return skipped;
  std::vector<int> free;
  for (int i = first; i <= last; ++i) {
    auto *row = map + (i - first) * width;
    if (std::all_of(row, row + width, [](KeySym k) { return !k; }))
      free.push_back(i);
  }
  XFree(map);
  Mapping mapping{d, {}};
  std::vector<int> keys;
  for (auto *p = text.c_str(); *p; p = g_utf8_next_char(p)) {
    auto ch = g_utf8_get_char(p);
    if (g_unichar_iscntrl(ch) || keys.size() >= 64)
      return skipped;
    const KeySym symbol = ch <= 255 ? ch : 0x01000000 | ch;
    if (!mapping.codes.count(symbol)) {
      if (free.empty() || !ready(d, target))
        return skipped;
      const int code = free.back();
      free.pop_back();
      std::vector<KeySym> row(width, symbol);
      XChangeKeyboardMapping(d, code, width, row.data(), 1);
      mapping.codes[symbol] = code;
    }
    keys.push_back(mapping.codes[symbol]);
  }
  XSync(d, False);
  bool sent = false;
  for (int key : keys) {
    if (!ready(d, target))
      return sent ? uncertain : skipped;
    sent = true;
    if (!XTestFakeKeyEvent(d, key, True, 0))
      failed = true;
    if (!XTestFakeKeyEvent(d, key, False, 0))
      failed = true;
    XSync(d, False);
    usleep(25000);
  }
  usleep(100000);
  return failed ? uncertain : 0;
}

int escape(Display *d) {
  auto code = XKeysymToKeycode(d, XK_Escape);
  if (!code)
    return skipped;
  for (unsigned mask : {0, LockMask, Mod2Mask, LockMask | Mod2Mask})
    XGrabKey(d, code, mask, DefaultRootWindow(d), False, GrabModeAsync,
             GrabModeAsync);
  XSync(d, False);
  pollfd fds[] = {{ConnectionNumber(d), POLLIN, 0}, {STDIN_FILENO, POLLIN, 0}};
  while (!failed) {
    while (XPending(d)) {
      XEvent event;
      XNextEvent(d, &event);
      if (event.type == KeyPress)
        return 0;
    }
    if (poll(fds, 2, -1) <= 0 || fds[1].revents)
      break;
  }
  return skipped;
}
} // namespace

int main(int argc, char **argv) {
  if (argc < 2)
    return skipped;
  std::string command(argv[1]);
  if (command == "accessible")
    return accessibleFocus();
  if (command == "wayland-offer") return offerClipboard();
  if (argc == 3 && (command == "wayland-paste" || command == "wayland-terminal"))
    return waylandPaste(command == "wayland-terminal", argv[2]);
  auto *d = XOpenDisplay(nullptr);
  if (!d)
    return skipped;
  XSetErrorHandler(onError);
  int a, b, c, e;
  if (command == "focus") {
    auto value = focus(d);
    if (value.empty() || failed)
      return skipped;
    std::cout << value;
    return 0;
  }
  if (command == "escape")
    return escape(d);
  if (!XTestQueryExtension(d, &a, &b, &c, &e))
    return skipped;
  if (command == "probe")
    return 0;
  if (argc != 3)
    return skipped;
  if (command == "unicode")
    return unicode(d, argv[2]);
  if (command == "paste" || command == "terminal")
    return paste(d, argv[2], command == "terminal");
  return skipped;
}
