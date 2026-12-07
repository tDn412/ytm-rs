#ifndef YTM_IOS_H
#define YTM_IOS_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

void ytm_free_string(char *ptr);

char *ytm_init(const char *data_dir, const char *downloads_dir);
char *ytm_home(const char *params);
char *ytm_search(const char *query);
char *ytm_library(void);
char *ytm_collection(const char *browse_id);
char *ytm_resolve_stream(const char *video_id);
char *ytm_resolve_recovery_stream(const char *video_id);
char *ytm_download_song(const char *track_json);
char *ytm_list_downloads(void);
char *ytm_delete_download(const char *video_id);
bool ytm_is_downloaded(const char *video_id);
char *ytm_lyrics(const char *video_id, const char *title, const char *artist, const char *album, uint64_t duration_ms);
char *ytm_set_cookies(const char *cookie_header);
bool ytm_is_signed_in(void);
char *ytm_sign_out(void);

#ifdef __cplusplus
}
#endif

#endif
