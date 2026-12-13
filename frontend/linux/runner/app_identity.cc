#include "app_identity.h"

#include <gtk/gtk.h>
#include <map>
#include <string>

namespace {
struct Apps {
  GList* entries = g_app_info_get_all();
  std::map<std::string, GAppInfo*> by_id;
  ~Apps() { g_list_free_full(entries, g_object_unref); }
};

std::string lower(const char* value) {
  g_autofree char* folded = g_utf8_strdown(value, -1);
  return folded;
}

// Keep the launcher inventory off the GTK thread. Never run desktop entries.
void index_apps(GTask* task, gpointer, gpointer, GCancellable*) {
  auto* apps = new Apps;
  for (GList* item = apps->entries; item; item = item->next) {
    auto* app = G_APP_INFO(item->data);
    if (!g_app_info_should_show(app) || !g_app_info_get_icon(app)) continue;
    const char* executable = g_app_info_get_executable(app);
    if (executable) {
      g_autofree char* base = g_path_get_basename(executable);
      const auto key = lower(base);
      // Wrappers are shared by many unrelated launcher entries.
      if (key != "env" && key != "flatpak" && key != "sh" && key != "bash" &&
          key != "snap" && key != "python3" && key != "electron" && key != "java") {
        apps->by_id.emplace(key, app);
      }
    }
    if (const char* id = g_app_info_get_id(app)) {
      std::string key = lower(id);
      if (g_str_has_suffix(key.c_str(), ".desktop")) key.resize(key.size() - 8);
      apps->by_id[key] = app;
      const auto dot = key.rfind('.');
      if (dot != std::string::npos) apps->by_id.emplace(key.substr(dot + 1), app);
    }
  }
  g_task_return_pointer(task, apps, [](gpointer data) {
    delete static_cast<Apps*>(data);
  });
}

FlValue* identity(const char* label, GIcon* image) {
  auto* result = fl_value_new_map();
  fl_value_set_string_take(result, "label", fl_value_new_string(label));
  g_autoptr(GtkIconInfo) icon = gtk_icon_theme_lookup_by_gicon(
      gtk_icon_theme_get_default(), image, 64, GTK_ICON_LOOKUP_FORCE_SIZE);
  if (!icon) return result;
  g_autoptr(GdkPixbuf) pixels = gtk_icon_info_load_icon(icon, nullptr);
  g_autofree char* bytes = nullptr;
  gsize size = 0;
  if (pixels && gdk_pixbuf_save_to_buffer(pixels, &bytes, &size, "png", nullptr, nullptr)) {
    fl_value_set_string_take(result, "icon", fl_value_new_uint8_list(
        reinterpret_cast<const uint8_t*>(bytes), size));
  }
  return result;
}

struct Lookup {
  FlMethodCall* call;
  Apps* apps;
  FlValue* result = fl_value_new_map();
  size_t next = 0;
  ~Lookup() {
    g_object_unref(call);
    fl_value_unref(result);
    delete apps;
  }
};

// GTK theme lookups need its main thread. Yield between icons during scrolling.
gboolean lookup_next(gpointer data) {
  auto* lookup = static_cast<Lookup*>(data);
  auto* ids = fl_method_call_get_args(lookup->call);
  while (lookup->next < fl_value_get_length(ids)) {
    auto* value = fl_value_get_list_value(ids, lookup->next++);
    if (fl_value_get_type(value) != FL_VALUE_TYPE_STRING) continue;
    const char* id = fl_value_get_string(value);
    auto key = lower(id);
    const auto& apps = lookup->apps->by_id;
    auto found = apps.find(key);
    if (found == apps.end() && g_str_has_suffix(key.c_str(), "-bin")) {
      found = apps.find(key.substr(0, key.size() - 4));
    }
    if (found != apps.end()) {
      auto* app = found->second;
      fl_value_set_string_take(lookup->result, id,
          identity(g_app_info_get_name(app), g_app_info_get_icon(app)));
    } else if (gtk_icon_theme_has_icon(gtk_icon_theme_get_default(), id)) {
      g_autoptr(GIcon) icon = g_themed_icon_new(id);
      fl_value_set_string_take(lookup->result, id, identity(id, icon));
    } else {
      continue;
    }
    return G_SOURCE_CONTINUE;
  }
  fl_method_call_respond_success(lookup->call, lookup->result, nullptr);
  return G_SOURCE_REMOVE;
}

void indexed(GObject* call, GAsyncResult* result, gpointer) {
  auto* apps = static_cast<Apps*>(g_task_propagate_pointer(G_TASK(result), nullptr));
  auto* lookup = new Lookup{FL_METHOD_CALL(g_object_ref(call)), apps};
  g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, lookup_next, lookup,
                  [](gpointer data) { delete static_cast<Lookup*>(data); });
}

void handle(FlMethodChannel*, FlMethodCall* call, gpointer) {
  if (g_strcmp0(fl_method_call_get_name(call), "lookup") ||
      fl_value_get_type(fl_method_call_get_args(call)) != FL_VALUE_TYPE_LIST) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  g_autoptr(GTask) task = g_task_new(call, nullptr, indexed, nullptr);
  g_task_run_in_thread(task, index_apps);
}
}  // namespace

void register_app_identity(FlBinaryMessenger* messenger) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      messenger, "dev.connective/app_identity", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, handle, nullptr, nullptr);
}
