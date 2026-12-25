#include "my_application.h"

#include <cstdio>
#include <cstring>

int main(int argc, char** argv) {
  // Version queries must never activate GTK, start a daemon or open a profile.
  if (argc == 2 && std::strcmp(argv[1], "--version") == 0) {
    std::puts("Connective " CONNECTIVE_VERSION);
    return 0;
  }
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
