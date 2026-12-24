// 仅由一次性 nextalk-input 子进程调用。虚拟键盘使用标准的 V 键位，
// 避免 GTK 3 把动态分配的第一个键位当作 Escape 而忽略粘贴快捷键。
#include "virtual-keyboard.h"
#include "wlr-data-control.h"
#include <cerrno>
#include <csignal>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <linux/input-event-codes.h>
#include <string>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <xkbcommon/xkbcommon.h>

namespace {
struct Devices {
  wl_seat *seat = nullptr;
  zwp_virtual_keyboard_manager_v1 *manager = nullptr;
  zwlr_data_control_manager_v1 *control = nullptr;
  int seats = 0;
};

void add(void *data, wl_registry *registry, uint32_t id, const char *name,
         uint32_t) {
  auto &devices = *static_cast<Devices *>(data);
  if (!strcmp(name, wl_seat_interface.name)) {
    ++devices.seats;
    devices.seat = static_cast<wl_seat *>(
        wl_registry_bind(registry, id, &wl_seat_interface, 1));
  } else if (!strcmp(name, zwlr_data_control_manager_v1_interface.name)) {
    devices.control =
        static_cast<zwlr_data_control_manager_v1 *>(wl_registry_bind(
            registry, id, &zwlr_data_control_manager_v1_interface, 1));
  } else if (!strcmp(name, zwp_virtual_keyboard_manager_v1_interface.name)) {
    devices.manager =
        static_cast<zwp_virtual_keyboard_manager_v1 *>(wl_registry_bind(
            registry, id, &zwp_virtual_keyboard_manager_v1_interface, 1));
  }
}

uint32_t now() {
  timespec ts{};
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
} // namespace

int accessibleFocus(const std::string *expected);
int waylandPaste(bool terminal, const std::string &target) {
  alarm(2);
  auto *display = wl_display_connect(nullptr);
  if (!display)
    return 2;
  Devices devices;
  auto *registry = wl_display_get_registry(display);
  const wl_registry_listener listener = {
      add, [](void *, wl_registry *, uint32_t) {}};
  wl_registry_add_listener(registry, &listener, &devices);
  if (wl_display_roundtrip(display) < 0 || devices.seats != 1 ||
      !devices.manager)
    return 2;

  auto *ctx = xkb_context_new(XKB_CONTEXT_NO_ENVIRONMENT_NAMES);
  if (!ctx)
    return 2;
  xkb_rule_names rules{};
  rules.layout = "us";
  auto *map =
      xkb_keymap_new_from_names(ctx, &rules, XKB_KEYMAP_COMPILE_NO_FLAGS);
  if (!map)
    return 2;
  char *text = xkb_keymap_get_as_string(map, XKB_KEYMAP_FORMAT_TEXT_V1);
  if (!text)
    return 2;
  const auto ctrl = xkb_keymap_mod_get_index(map, XKB_MOD_NAME_CTRL);
  const auto shift = xkb_keymap_mod_get_index(map, XKB_MOD_NAME_SHIFT);
  if (ctrl >= 32 || shift >= 32)
    return 2;
  auto size = strlen(text) + 1;
  int fd = memfd_create("nextalk-keymap", MFD_CLOEXEC);
  if (fd < 0 || write(fd, text, size) != static_cast<ssize_t>(size))
    return 2;
  auto *keyboard = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(
      devices.manager, devices.seat);
  zwp_virtual_keyboard_v1_keymap(keyboard, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd,
                                 size);
  close(fd);
  free(text);
  xkb_keymap_unref(map);
  xkb_context_unref(ctx);
  if (wl_display_roundtrip(display) < 0)
    return 2;
  // 只在唯一的活动窗口仍匹配时发送。失败时随进程退出关闭连接。
  if (accessibleFocus(&target) != 0)
    return 2;
  const uint32_t mask = (1u << ctrl) | (terminal ? (1u << shift) : 0u);
  zwp_virtual_keyboard_v1_modifiers(keyboard, mask, 0, 0, 0);
  zwp_virtual_keyboard_v1_key(keyboard, now(), KEY_V,
                              WL_KEYBOARD_KEY_STATE_PRESSED);
  zwp_virtual_keyboard_v1_key(keyboard, now(), KEY_V,
                              WL_KEYBOARD_KEY_STATE_RELEASED);
  zwp_virtual_keyboard_v1_modifiers(keyboard, 0, 0, 0, 0);
  if (wl_display_roundtrip(display) < 0)
    return 3;
  zwp_virtual_keyboard_v1_destroy(keyboard);
  wl_display_flush(display);
  return 0;
}

// GTK 可能在异步读取完成前取消已失去所有权的选区。提供完数据后继续
// 保持所有权，由调用者在读取完成或取消时结束进程。只输出状态，不输出正文。
namespace {
using Source = zwlr_data_control_source_v1;
using Device = zwlr_data_control_device_v1;
using Offer = zwlr_data_control_offer_v1;
// 告诉 Klipper 等剪贴板管理器不要把临时内容记进历史
constexpr char kPrivate[] = "x-kde-passwordManagerHint";
void provide(void *user, Source *, const char *mime, int32_t fd) {
  if (!strcmp(mime, kPrivate)) {
    if (write(fd, "secret", 6) < 0) {
      // 对方已经关闭，不影响正文
    }
    close(fd);
    return;
  }
  const auto &text = *static_cast<const std::string *>(user);
  size_t sent = 0;
  if (!strcmp(mime, "text/plain;charset=utf-8") ||
      !strcmp(mime, "text/plain") || !strcmp(mime, "UTF8_STRING")) {
    while (sent < text.size()) {
      ssize_t n = write(fd, text.data() + sent, text.size() - sent);
      if (n < 0 && errno == EINTR)
        continue;
      if (n <= 0)
        break;
      sent += n;
    }
  }
  close(fd);
  if (sent == text.size())
    std::cout << "read" << std::endl;
}
} // namespace

int offerClipboard() {
  alarm(8);
  signal(SIGPIPE, SIG_IGN);
  std::string text((std::istreambuf_iterator<char>(std::cin)), {});
  if (text.empty())
    return 2;
  auto *display = wl_display_connect(nullptr);
  if (!display)
    return 2;
  Devices devices;
  auto *registry = wl_display_get_registry(display);
  const wl_registry_listener listener = {
      add, [](void *, wl_registry *, uint32_t) {}};
  wl_registry_add_listener(registry, &listener, &devices);
  if (wl_display_roundtrip(display) < 0 || devices.seats != 1 ||
      !devices.control)
    return 2;
  auto *device = zwlr_data_control_manager_v1_get_data_device(devices.control,
                                                              devices.seat);
  auto *source =
      zwlr_data_control_manager_v1_create_data_source(devices.control);
  const zwlr_data_control_device_v1_listener events = {
      [](void *, Device *, Offer *offer) {
        zwlr_data_control_offer_v1_destroy(offer);
      },
      [](void *, Device *, Offer *) {}, [](void *, Device *) { _exit(2); },
      nullptr};
  const zwlr_data_control_source_v1_listener callbacks = {
      provide, [](void *, Source *) { _exit(0); }};
  zwlr_data_control_device_v1_add_listener(device, &events, nullptr);
  zwlr_data_control_source_v1_add_listener(source, &callbacks, &text);
  for (auto type : {"text/plain;charset=utf-8", "text/plain", "UTF8_STRING",
                    kPrivate})
    zwlr_data_control_source_v1_offer(source, type);
  zwlr_data_control_device_v1_set_selection(device, source);
  if (wl_display_roundtrip(display) < 0)
    return 2;
  std::cout << "ready" << std::endl;
  while (wl_display_dispatch(display) >= 0) {
  }
  return 2;
}
