#ifndef CCURL_H
#define CCURL_H
#include <stddef.h>

// A small wrapper around macOS's libcurl for FTP: its option function takes any number of arguments,
// which Swift can't call.

typedef enum { ccurl_plain = 0, ccurl_explicit_tls = 1, ccurl_implicit_tls = 2 } ccurl_security;

typedef struct {
  const char *_Nonnull url;
  const char *_Nonnull user;
  const char *_Nonnull password;
  ccurl_security security;
  // Sent instead of the usual listing command.
  const char *_Nullable listing;
  // Sent on its own after signing in, such as "DELE name".
  const char *_Nullable command;
  const char *_Nullable range;
  int upload;
  int append;
} ccurl_request;

// Gets or fills bytes. Returning fewer than offered stops a download; 0 ends an upload.
typedef size_t (*ccurl_data)(char *_Nonnull bytes, size_t count, void *_Nullable context);
// Returns something other than 0 to stop.
typedef int (*ccurl_progress)(void *_Nullable context, long long uploaded);

void *_Nullable ccurl_open(void);
void ccurl_close(void *_Nonnull handle);
// Returns curl's error code, 0 if it worked. `reply` gets the server's last answer code.
int ccurl_perform(
  void *_Nonnull handle, const ccurl_request *_Nonnull request, ccurl_data _Nonnull receive, ccurl_data _Nonnull send,
  ccurl_progress _Nonnull progress, void *_Nullable context, long *_Nonnull reply);

extern const size_t ccurl_stop;

#endif
