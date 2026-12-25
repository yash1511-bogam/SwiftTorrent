// Runs a script with the Python inside yt-dlp, which comes as a library without a program of its own.
// Usage: python <library> <arguments for Python>
#include <dlfcn.h>
#include <stdio.h>

int main(int argc, char **argv) {
  void *python = argc > 1 ? dlopen(argv[1], RTLD_NOW | RTLD_GLOBAL) : NULL;
  int (*run)(int, char **) = python ? (int (*)(int, char **))dlsym(python, "Py_BytesMain") : NULL;
  if (!run) {
    fprintf(stderr, "error: can't load Python: %s\n", dlerror());
    return 1;
  }
  argv[1] = argv[0];
  return run(argc - 1, argv + 1);
}
