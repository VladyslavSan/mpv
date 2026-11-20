// Smoke test for a libmpv build. It needs no ffmpeg tool and no media file:
// the clips are raw video made from zeroes.
//
//   smoke <scratch-dir> <network: skip|soft|hard>
//
// Checks:
//   1. vo=image writes a JPEG and a PNG at the size the lavfi scale filter asks for.
//   2. Lua is built in: the osc and ytdl options exist, and a Lua script runs.
//   3. The https protocol is available.
//   3b. libass draws an ASS file onto the picture (through CoreText fonts).
//   4. A render context can be made on an offscreen CGL 3.2 core context.
//   5. TLS: a page that is not media fails as an unknown format (the handshake
//      worked, so the system trust store is used), and a page with an expired
//      certificate fails at the TLS layer (verification is on).
// Exit status is 0 when every required check passed.

#include <CoreFoundation/CoreFoundation.h>
#include <OpenGL/OpenGL.h>
#include <dlfcn.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <mpv/client.h>
#include <mpv/render.h>
#include <mpv/render_gl.h>

static int failures = 0;
static int skipped = 0;

// Last log lines of the current player, shown when a check fails.
static char log_ring[16][512];
static int log_count = 0;
static char log_all[16384];

static void pass(const char *name) { printf("PASS  %s\n", name); }
static void fail(const char *name, const char *fmt, ...) {
    va_list ap;
    printf("FAIL  %s: ", name);
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    printf("\n");
    int n = log_count < 16 ? log_count : 16;
    for (int i = 0; i < n; i++)
        printf("      log: %s", log_ring[(log_count - n + i) % 16]);
    failures++;
}

static void note_log(const mpv_event_log_message *m) {
    snprintf(log_ring[log_count % 16], sizeof log_ring[0], "[%s] %s", m->prefix, m->text);
    log_count++;
    size_t used = strlen(log_all);
    snprintf(log_all + used, sizeof log_all - used, "[%s] %s", m->prefix, m->text);
}

static mpv_handle *new_player(const char *const *opts) {
    mpv_handle *h = mpv_create();
    if (!h) return NULL;
    log_count = 0;
    log_all[0] = 0;
    mpv_set_option_string(h, "config", "no");
    mpv_set_option_string(h, "terminal", "no");
    mpv_set_option_string(h, "ao", "null");
    mpv_set_option_string(h, "load-scripts", "no");
    mpv_set_option_string(h, "ytdl", "no");
    mpv_request_log_messages(h, "warn");
    for (; opts && opts[0]; opts += 2) mpv_set_option_string(h, opts[0], opts[1]);
    if (mpv_initialize(h) < 0) {
        mpv_destroy(h);
        return NULL;
    }
    return h;
}

// Waits for the end of the file. Returns the end-file error (0 on success), or
// 1 on timeout.
static int play_and_wait(mpv_handle *h, const char *file, double timeout_s) {
    const char *cmd[] = {"loadfile", file, NULL};
    int rc = mpv_command(h, cmd);
    if (rc < 0) return rc;
    double waited = 0;
    while (waited < timeout_s) {
        mpv_event *ev = mpv_wait_event(h, 0.1);
        waited += 0.1;
        if (ev->event_id == MPV_EVENT_LOG_MESSAGE) note_log(ev->data);
        else if (ev->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *ef = ev->data;
            return ef->reason == MPV_END_FILE_REASON_ERROR ? ef->error : 0;
        } else if (ev->event_id == MPV_EVENT_SHUTDOWN) return MPV_ERROR_GENERIC;
    }
    return 1;
}

static void drain(mpv_handle *h) {
    for (;;) {
        mpv_event *ev = mpv_wait_event(h, 0);
        if (ev->event_id == MPV_EVENT_NONE) break;
        if (ev->event_id == MPV_EVENT_LOG_MESSAGE) note_log(ev->data);
    }
}

// --- image size readers ---------------------------------------------------------

static unsigned char *slurp(const char *path, long *len) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    *len = ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *b = malloc(*len + 1);
    if (b && fread(b, 1, *len, f) != (size_t)*len) { free(b); b = NULL; }
    fclose(f);
    return b;
}

static int jpeg_width(const char *path) {
    long n;
    unsigned char *b = slurp(path, &n);
    if (!b) return -1;
    int w = -1;
    if (n > 4 && b[0] == 0xFF && b[1] == 0xD8) {
        long i = 2;
        while (i + 9 < n) {
            if (b[i] != 0xFF) { i++; continue; }
            int m = b[i + 1];
            if (m >= 0xC0 && m <= 0xCF && m != 0xC4 && m != 0xC8 && m != 0xCC) {
                w = (b[i + 7] << 8) | b[i + 8];
                break;
            }
            i += 2 + ((b[i + 2] << 8) | b[i + 3]);
        }
    }
    free(b);
    return w;
}

static int png_width(const char *path) {
    long n;
    unsigned char *b = slurp(path, &n);
    if (!b) return -1;
    int w = -1;
    static const unsigned char sig[8] = {0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A};
    if (n > 24 && memcmp(b, sig, 8) == 0)
        w = (b[16] << 24) | (b[17] << 16) | (b[18] << 8) | b[19];
    free(b);
    return w;
}

// --- checks ---------------------------------------------------------------------

static const char *scratch;

static void check_images(const char *format) {
    char name[64], outdir[1024], raw[1024], jpg[1100];
    snprintf(name, sizeof name, "image writer: %s through vf=lavfi scale", format);
    snprintf(outdir, sizeof outdir, "%s/img-%s", scratch, format);
    snprintf(raw, sizeof raw, "%s/raw.yuv", scratch);
    char cmd[2200];
    snprintf(cmd, sizeof cmd, "mkdir -p '%s' && rm -f '%s'/*", outdir, outdir);
    if (system(cmd) != 0) { fail(name, "cannot make %s", outdir); return; }

    const char *opts[] = {
        "vo", "image", "vo-image-format", format, "vo-image-outdir", outdir,
        "demuxer", "rawvideo", "demuxer-rawvideo-w", "640", "demuxer-rawvideo-h", "360",
        "demuxer-rawvideo-mp-format", "yuv420p", "vf", "lavfi=[scale=320:-2]",
        "frames", "1", NULL,
    };
    mpv_handle *h = new_player(opts);
    if (!h) { fail(name, "player did not start"); return; }
    int rc = play_and_wait(h, raw, 20);
    drain(h);
    if (rc != 0) fail(name, "playback ended with %s", rc == 1 ? "a timeout" : mpv_error_string(rc));
    else {
        snprintf(jpg, sizeof jpg, "%s/00000001.%s", outdir, strcmp(format, "jpg") == 0 ? "jpg" : "png");
        int w = strcmp(format, "jpg") == 0 ? jpeg_width(jpg) : png_width(jpg);
        if (w == 320) pass(name);
        else fail(name, "%s is %d px wide, expected 320", jpg, w);
    }
    mpv_terminate_destroy(h);
}

// Writes one PNG of the raw clip with an ASS file loaded, shown or hidden. Returns the PNG's
// size in bytes, or -1.
static long subtitle_image(const char *tag, const char *ass, const char *visible) {
    char outdir[1024], raw[1024], cmd[2200], png[1100];
    snprintf(outdir, sizeof outdir, "%s/sub-%s", scratch, tag);
    snprintf(raw, sizeof raw, "%s/raw.yuv", scratch);
    snprintf(cmd, sizeof cmd, "mkdir -p '%s' && rm -f '%s'/*", outdir, outdir);
    if (system(cmd) != 0) return -1;
    const char *opts[] = {
        "vo", "image", "vo-image-format", "png", "vo-image-outdir", outdir,
        "demuxer", "rawvideo", "demuxer-rawvideo-w", "640", "demuxer-rawvideo-h", "360",
        "demuxer-rawvideo-mp-format", "yuv420p", "frames", "1",
        "sub-auto", "no", "sub-visibility", visible, "sub-files", ass,
        NULL,
    };
    mpv_handle *h = new_player(opts);
    if (!h) return -1;
    int rc = play_and_wait(h, raw, 20);
    drain(h);
    long size = -1;
    if (rc == 0) {
        snprintf(png, sizeof png, "%s/00000001.png", outdir);
        long n;
        unsigned char *b = slurp(png, &n);
        if (b) { size = n; free(b); }
    }
    mpv_terminate_destroy(h);
    return size;
}

static void check_subtitles(void) {
    const char *name = "subtitles: libass draws an ASS file onto the picture";
    char ass[1100];
    snprintf(ass, sizeof ass, "%s/test.ass", scratch);
    FILE *f = fopen(ass, "w");
    if (!f) { fail(name, "cannot write %s", ass); return; }
    fputs("[Script Info]\nScriptType: v4.00+\nPlayResX: 640\nPlayResY: 360\n\n"
          "[V4+ Styles]\n"
          "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, "
          "Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, "
          "Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n"
          "Style: Default,Helvetica,48,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,"
          "0,0,0,0,100,100,0,0,1,2,0,5,10,10,10,1\n\n"
          "[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
          "Dialogue: 0,0:00:00.00,0:00:10.00,Default,,0,0,0,,Smoke test subtitle\n", f);
    fclose(f);
    long plain = subtitle_image("hidden", ass, "no");
    long with = subtitle_image("shown", ass, "yes");
    printf("      PNG with the subtitle hidden: %ld bytes, shown: %ld bytes\n", plain, with);
    if (plain > 0 && with > plain * 2) pass(name);
    else fail(name, "the picture did not change (%ld vs %ld bytes)", plain, with);
}

static void check_lua(void) {
    const char *name = "lua: osc and ytdl options, and a script runs";
    char script[1100];
    snprintf(script, sizeof script, "%s/probe.lua", scratch);
    FILE *f = fopen(script, "w");
    if (!f) { fail(name, "cannot write %s", script); return; }
    fputs("mp.set_property_native('user-data/probe', 'lua-ran')\n", f);
    fclose(f);

    mpv_handle *h = mpv_create();
    if (!h) { fail(name, "mpv_create failed"); return; }
    mpv_set_option_string(h, "config", "no");
    mpv_set_option_string(h, "terminal", "no");
    mpv_set_option_string(h, "vo", "null");
    mpv_set_option_string(h, "ao", "null");
    mpv_set_option_string(h, "idle", "yes");
    int a = mpv_set_option_string(h, "osc", "no");
    int b = mpv_set_option_string(h, "ytdl", "no");
    if (a < 0 || b < 0) {
        fail(name, "osc: %s, ytdl: %s", mpv_error_string(a), mpv_error_string(b));
        mpv_destroy(h);
        return;
    }
    if (mpv_initialize(h) < 0) { fail(name, "initialize failed"); mpv_destroy(h); return; }
    const char *cmd[] = {"load-script", script, NULL};
    int rc = mpv_command(h, cmd);
    // Read as a node: the string form of a user-data string is quoted.
    char found[64] = "";
    for (int i = 0; i < 50 && rc >= 0 && !found[0]; i++) {
        mpv_node node;
        if (mpv_get_property(h, "user-data/probe", MPV_FORMAT_NODE, &node) >= 0) {
            if (node.format == MPV_FORMAT_STRING) snprintf(found, sizeof found, "%s", node.u.string);
            mpv_free_node_contents(&node);
        }
        if (!found[0]) mpv_wait_event(h, 0.1);
    }
    if (strcmp(found, "lua-ran") == 0) pass(name);
    else fail(name, "load-script returned %s, probe is '%s'", mpv_error_string(rc), found);
    mpv_terminate_destroy(h);
}

static void check_https(void) {
    const char *name = "protocol-list has https";
    mpv_handle *h = new_player(NULL);
    if (!h) { fail(name, "player did not start"); return; }
    char *list = mpv_get_property_string(h, "protocol-list");
    if (list && strstr(list, "https")) pass(name);
    else fail(name, "protocol-list is '%s'", list ? list : "(null)");
    if (list) mpv_free(list);
    mpv_terminate_destroy(h);
}

static void *gl_proc(void *ctx, const char *name) {
    (void)ctx;
    static void *lib;
    if (!lib) lib = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY);
    return lib ? dlsym(lib, name) : NULL;
}

static void check_render(void) {
    const char *name = "render context on an offscreen CGL 3.2 core context";
    CGLPixelFormatAttribute attrs[] = {
        kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core, (CGLPixelFormatAttribute)0,
    };
    CGLPixelFormatObj pf = NULL;
    GLint npf = 0;
    CGLContextObj cgl = NULL;
    if (CGLChoosePixelFormat(attrs, &pf, &npf) != kCGLNoError || !pf) { fail(name, "no pixel format"); return; }
    if (CGLCreateContext(pf, NULL, &cgl) != kCGLNoError || !cgl) { fail(name, "no CGL context"); return; }
    CGLSetCurrentContext(cgl);

    const char *opts[] = {"vo", "libmpv", NULL};
    mpv_handle *h = new_player(opts);
    if (!h) { fail(name, "player did not start"); return; }
    mpv_opengl_init_params init = {.get_proc_address = gl_proc};
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_OPENGL},
        {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &init},
        {0},
    };
    mpv_render_context *rc = NULL;
    int err = mpv_render_context_create(&rc, h, params);
    drain(h);
    if (err < 0) fail(name, "mpv_render_context_create: %s", mpv_error_string(err));
    else {
        pass(name);
        mpv_render_context_free(rc);
    }
    mpv_terminate_destroy(h);
    CGLSetCurrentContext(NULL);
    CGLDestroyContext(cgl);
    CGLDestroyPixelFormat(pf);
}

static void check_tls(void) {
    const char *name1 = "tls: https://badssl.com/ fails as an unknown format (handshake ok)";
    const char *name2 = "tls: https://expired.badssl.com/ fails at the TLS layer (verification on)";
    const char *opts[] = {"vo", "null", "network-timeout", "15", NULL};

    mpv_handle *h = new_player(opts);
    if (!h) { fail(name1, "player did not start"); return; }
    int rc = play_and_wait(h, "https://badssl.com/", 30);
    drain(h);
    if (rc == MPV_ERROR_UNKNOWN_FORMAT) pass(name1);
    else fail(name1, "end-file error was %s", rc == 1 ? "a timeout" : mpv_error_string(rc));
    mpv_terminate_destroy(h);

    h = new_player(opts);
    if (!h) { fail(name2, "player did not start"); return; }
    rc = play_and_wait(h, "https://expired.badssl.com/", 30);
    drain(h);
    int tls_words = strcasestr(log_all, "tls") || strcasestr(log_all, "ssl") ||
                    strcasestr(log_all, "certificate") || strcasestr(log_all, "handshake");
    if (rc == MPV_ERROR_LOADING_FAILED && tls_words) pass(name2);
    else fail(name2, "end-file error was %s, TLS words in the log: %s",
              rc == 1 ? "a timeout" : mpv_error_string(rc), tls_words ? "yes" : "no");
    mpv_terminate_destroy(h);
}

int main(int argc, char **argv) {
    if (argc != 3) { fprintf(stderr, "usage: smoke <scratch-dir> <skip|soft|hard>\n"); return 2; }
    setvbuf(stdout, NULL, _IOLBF, 0);
    scratch = argv[1];
    const char *network = argv[2];

    printf("client API version %lu\n", mpv_client_api_version());

    // 640x360 yuv420p, 5 frames of zeroes.
    char raw[1100], cmd[2300];
    snprintf(raw, sizeof raw, "%s/raw.yuv", scratch);
    snprintf(cmd, sizeof cmd, "head -c %d /dev/zero > '%s'", 640 * 360 * 3 / 2 * 5, raw);
    if (system(cmd) != 0) { fprintf(stderr, "cannot write %s\n", raw); return 2; }

    check_images("jpg");
    check_images("png");
    check_subtitles();
    check_lua();
    check_https();
    check_render();

    if (strcmp(network, "skip") == 0) {
        printf("SKIP  tls checks (no network)\n");
        skipped++;
    } else {
        int before = failures;
        check_tls();
        if (failures > before && strcmp(network, "soft") == 0) {
            printf("WARN  tls checks failed, but the network mode is soft\n");
            failures = before;
        }
    }

    printf("VERDICT: smoke %s (%d failed, %d skipped)\n", failures ? "FAILED" : "OK", failures, skipped);
    return failures ? 1 : 0;
}
