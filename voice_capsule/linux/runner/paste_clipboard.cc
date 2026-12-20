#include "paste_clipboard.h"
#include <cstring>
#include <gtk/gtk.h>
#include <string>

namespace {
struct Paste {
  FlMethodCall *call;
  gint64 deadline;
  gulong watch;
  std::string text, previous;
  bool changed = false, had_text = false, read = false;
};
Paste *current = nullptr;

void answer(FlMethodCall *call, bool success) {
  g_autoptr(FlValue) result = fl_value_new_bool(success);
  fl_method_call_respond_success(call, result, nullptr);
}

void provide(GtkClipboard *, GtkSelectionData *data, guint, gpointer user) {
  auto *p = static_cast<Paste *>(user);
  if (gtk_selection_data_set_text(data, p->text.c_str(), -1))
    p->read = true;
}

void lost(GtkClipboard *, gpointer user) {
  auto *p = static_cast<Paste *>(user);
  if (current == p)
    current = nullptr;
  delete p;
}

void begin(GtkClipboard *clipboard, const char *old, gpointer user) {
  auto *p = static_cast<Paste *>(user);
  g_signal_handler_disconnect(clipboard, p->watch);
  auto *call = p->call;
  p->call = nullptr;
  bool ok = false;
  if (!p->changed && !current && (!p->had_text || old) &&
      g_get_monotonic_time() < p->deadline) {
    if (old)
      p->previous = old;
    auto *list = gtk_target_list_new(nullptr, 0);
    gtk_target_list_add_text_targets(list, 0);
    int count;
    auto *table = gtk_target_table_new_from_list(list, &count);
    ok = gtk_clipboard_set_with_data(clipboard, table, count, provide, lost, p);
    gtk_target_table_free(table, count);
    gtk_target_list_unref(list);
  }
  if (ok)
    current = p;
  else
    delete p;
  answer(call, ok);
  g_object_unref(call);
}

void targets(GtkClipboard *clipboard, GdkAtom *atoms, gint n, gpointer user) {
  auto *p = static_cast<Paste *>(user);
  // 不能无损恢复图片、文件、HTML 或应用私有格式时，不替换原剪贴板。
  for (int i = 0; i < n; ++i) {
    g_autofree char *name = gdk_atom_name(atoms[i]);
    if (!name || (!gtk_targets_include_text(atoms + i, 1) &&
                  strcmp(name, "TARGETS") && strcmp(name, "MULTIPLE") &&
                  strcmp(name, "TIMESTAMP") && strcmp(name, "SAVE_TARGETS"))) {
      p->changed = true;
      break;
    }
  }
  p->had_text = n > 0;
  if (!p->changed && p->had_text)
    gtk_clipboard_request_text(clipboard, begin, p);
  else
    begin(clipboard, nullptr, p);
}
} // namespace

bool handle_paste_clipboard(FlMethodCall *call) {
  auto *method = fl_method_call_get_name(call);
  if (!g_str_has_prefix(method, "pasteClipboard"))
    return false;
  auto *clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
  if (!strcmp(method, "pasteClipboardBegin")) {
    auto *args = fl_method_call_get_args(call);
    if (current || !args || fl_value_get_type(args) != FL_VALUE_TYPE_STRING) {
      answer(call, false);
      return true;
    }
    auto *p = new Paste{};
    p->call = FL_METHOD_CALL(g_object_ref(call));
    p->text = fl_value_get_string(args);
    p->deadline = g_get_monotonic_time() + G_TIME_SPAN_SECOND;
    p->watch = g_signal_connect(
        clipboard, "owner-change",
        G_CALLBACK(+[](GtkClipboard *, GdkEventOwnerChange *, gpointer data) {
          static_cast<Paste *>(data)->changed = true;
        }),
        p);
    gtk_clipboard_request_targets(clipboard, targets, p);
  } else if (!strcmp(method, "pasteClipboardEnd")) {
    // set_text/clear 同步触发 lost，先复制旧文本，所有权已转移时绝不回写。
    bool owned = current != nullptr;
    if (current && current->had_text) {
      auto previous = current->previous;
      gtk_clipboard_set_text(clipboard, previous.c_str(), -1);
    } else if (current) {
      gtk_clipboard_clear(clipboard);
    }
    answer(call, owned);
  } else if (!strcmp(method, "pasteClipboardReady")) {
    if (current)
      current->read = false;
    answer(call, current != nullptr);
  } else {
    answer(call, current && current->read);
  }
  return true;
}
