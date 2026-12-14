#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#include <glib/gstdio.h>
#include <unistd.h>
#include <utime.h>

#include <initializer_list>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"
#include "app_identity.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// In-app updates switch /opt/connective/current but leave the RPM's hicolor
// icons in place. Link the old launcher's icon name to the active bundle in
// the user's theme. symlink() never replaces a user's own icon or link.
static void refresh_launcher_icon(GApplication* application) {
  constexpr char icon[] =
      "/opt/connective/current/data/flutter_assets/assets/peek.png";
  constexpr char installed[] =
      "/usr/share/icons/hicolor/128x128/apps/connective.png";
  struct stat running, current;
  if (g_stat("/proc/self/exe", &running) != 0 ||
      g_stat("/opt/connective/current/connective", &current) != 0 ||
      running.st_dev != current.st_dev || running.st_ino != current.st_ino) {
    return;
  }

  // Fresh RPM installs already ship the matching 128px artwork.
  g_autoptr(GMappedFile) packaged = g_mapped_file_new(installed, FALSE, nullptr);
  g_autoptr(GMappedFile) active = g_mapped_file_new(icon, FALSE, nullptr);
  if (!packaged || !active) return;
  g_autoptr(GBytes) before = g_mapped_file_get_bytes(packaged);
  g_autoptr(GBytes) after = g_mapped_file_get_bytes(active);
  if (g_bytes_equal(before, after)) return;

  g_autofree char* theme =
      g_build_filename(g_get_user_data_dir(), "icons", "hicolor", nullptr);
  bool changed = false;
  for (int size : {16, 32, 48, 64, 128, 256}) {
    g_autofree char* dir = g_strdup_printf("%s/%dx%d/apps", theme, size, size);
    g_autofree char* path = g_build_filename(dir, "connective.png", nullptr);
    if (g_mkdir_with_parents(dir, 0755) == 0 && symlink(icon, path) == 0) {
      changed = true;
    }
  }
  if (!changed) return;
  g_utime(theme, nullptr);
  GDBusConnection* bus = g_application_get_dbus_connection(application);
  if (bus) {
    // KDE caches the desktop and panel icon groups independently.
    for (int group : {0, 3}) {
      g_dbus_connection_emit_signal(bus, nullptr, "/KIconLoader",
                                    "org.kde.KIconLoader", "iconChanged",
                                    g_variant_new("(i)", group), nullptr);
    }
  }
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  // Single-instance: a second launch activates the running primary.
  // Present the existing window instead of creating a new one.
  GList* windows = gtk_application_get_windows(GTK_APPLICATION(application));
  if (windows) {
    GtkWindow* existing = GTK_WINDOW(windows->data);
    gtk_window_present(existing);
    return;
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "connective");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "connective");
  }

  gtk_window_set_default_size(window, 1280, 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  register_app_identity(fl_engine_get_binary_messenger(fl_view_get_engine(view)));

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  // Unique app: a secondary launch forwards activation to the primary
  // and exits without creating a window or starting an engine.
  g_application_activate(application);
  *exit_status = 0;
  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
  refresh_launcher_icon(application);
  gtk_window_set_default_icon_name("connective");
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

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
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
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

  // Unique application: a second launch activates the existing primary
  // window and exits (single-instance guard, Bug 3).
  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID,
                                     "flags", G_APPLICATION_DEFAULT_FLAGS,
                                     nullptr));
}
