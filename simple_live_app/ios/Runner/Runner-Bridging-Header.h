#import "GeneratedPluginRegistrant.h"
#import <stdint.h>

typedef struct sl_mpv_render_param {
  int32_t type;
  void *data;
} sl_mpv_render_param;

typedef struct sl_mpv_opengl_init_params {
  void *(*get_proc_address)(void *ctx, const char *name);
  void *get_proc_address_ctx;
} sl_mpv_opengl_init_params;

typedef struct sl_mpv_opengl_fbo {
  int fbo;
  int w;
  int h;
  int internal_format;
} sl_mpv_opengl_fbo;
