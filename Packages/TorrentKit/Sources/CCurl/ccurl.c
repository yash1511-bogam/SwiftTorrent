#include "ccurl.h"
#include <curl/curl.h>

const size_t ccurl_stop = CURL_READFUNC_ABORT;

struct progress {
  ccurl_progress report;
  void *context;
};

static int report(void *data, curl_off_t dltotal, curl_off_t dlnow, curl_off_t ultotal, curl_off_t ulnow) {
  struct progress *progress = data;
  return progress->report(progress->context, ulnow);
}

static size_t receive_bytes(char *bytes, size_t size, size_t count, void *data) {
  void **pair = data;
  return ((ccurl_data)pair[0])(bytes, size * count, pair[1]);
}

void *ccurl_open(void) {
  static int ready = 0;
  if (!ready) ready = curl_global_init(CURL_GLOBAL_DEFAULT) == CURLE_OK;
  return curl_easy_init();
}

void ccurl_close(void *handle) { curl_easy_cleanup(handle); }

int ccurl_perform(
  void *handle, const ccurl_request *request, ccurl_data receive, ccurl_data send, ccurl_progress progress, void *context, long *reply) {
  struct progress state = {progress, context};
  void *receiver[2] = {(void *)receive, context};
  void *sender[2] = {(void *)send, context};
  struct curl_slist *commands = NULL;

  curl_easy_reset(handle);  // Keeps the connection for the next request.
  curl_easy_setopt(handle, CURLOPT_URL, request->url);
  curl_easy_setopt(handle, CURLOPT_PROTOCOLS_STR, "ftp,ftps");
  curl_easy_setopt(handle, CURLOPT_USERNAME, request->user);
  curl_easy_setopt(handle, CURLOPT_PASSWORD, request->password);
  curl_easy_setopt(handle, CURLOPT_USE_SSL, (long)(request->security == ccurl_plain ? CURLUSESSL_NONE : CURLUSESSL_ALL));
  // Many servers only accept file data over the same TLS session as the commands. macOS's libcurl can
  // continue a session with TLS 1.2, but not with 1.3.
  curl_easy_setopt(handle, CURLOPT_SSLVERSION, (long)(CURL_SSLVERSION_TLSv1_2 | CURL_SSLVERSION_MAX_TLSv1_2));
  curl_easy_setopt(handle, CURLOPT_NOSIGNAL, 1L);
  curl_easy_setopt(handle, CURLOPT_CONNECTTIMEOUT, 20L);
  curl_easy_setopt(handle, CURLOPT_SERVER_RESPONSE_TIMEOUT, 60L);
  curl_easy_setopt(handle, CURLOPT_FTP_FILEMETHOD, (long)CURLFTPMETHOD_NOCWD);
  curl_easy_setopt(handle, CURLOPT_FTP_SKIP_PASV_IP, 1L);
  curl_easy_setopt(handle, CURLOPT_TCP_KEEPALIVE, 1L);
  curl_easy_setopt(handle, CURLOPT_NOPROGRESS, 0L);
  curl_easy_setopt(handle, CURLOPT_XFERINFOFUNCTION, report);
  curl_easy_setopt(handle, CURLOPT_XFERINFODATA, &state);
  curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, receive_bytes);
  curl_easy_setopt(handle, CURLOPT_WRITEDATA, receiver);
  if (request->listing) curl_easy_setopt(handle, CURLOPT_CUSTOMREQUEST, request->listing);
  if (request->range) curl_easy_setopt(handle, CURLOPT_RANGE, request->range);
  if (request->command) {
    commands = curl_slist_append(NULL, request->command);
    curl_easy_setopt(handle, CURLOPT_QUOTE, commands);
    curl_easy_setopt(handle, CURLOPT_NOBODY, 1L);
  }
  if (request->upload) {
    curl_easy_setopt(handle, CURLOPT_UPLOAD, 1L);
    curl_easy_setopt(handle, CURLOPT_APPEND, (long)request->append);
    curl_easy_setopt(handle, CURLOPT_READFUNCTION, receive_bytes);
    curl_easy_setopt(handle, CURLOPT_READDATA, sender);
  }
  CURLcode code = curl_easy_perform(handle);
  curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, reply);
  curl_slist_free_all(commands);
  return code;
}
