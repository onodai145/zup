/* libcurl for the SMTP transport (src/mail/smtp_curl.zig). The type-checking macros of curl.h are
   C-only helpers that translate-c cannot express: the Zig call sites pass exactly typed values. */
#define CURL_DISABLE_TYPECHECK 1
#include <curl/curl.h>
