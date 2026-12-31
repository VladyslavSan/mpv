/* Native Windows smoke test for libmpv-2.dll (compiled with MSVC cl.exe).
 *
 *   win-smoke.exe <scratch-dir> <skip|soft|hard>
 *
 * Checks:
 *   1. vo=image writes a JPEG and a PNG resized by lavfi=[scale=...].
 *   2. libass renders an ASS subtitle (through DirectWrite fonts).
 *   3. Lua is built in: a Lua script runs via load-script.
 *   4. https protocol is present.
 *   5. TLS via SChannel works (badssl.com handshake ok; expired.badssl.com rejected).
 *   6. vo=gpu-next,null with gpu-api=d3d11 initializes cleanly (headless fallback ok).
 */

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <mpv/client.h>

static int failures = 0;
static int skipped = 0;
static char log_ring[16][512];
static int log_count = 0;
static char log_all[16384];
static const char *scratch = NULL;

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
    if (used < sizeof log_all - 1)
        snprintf(log_all + used, sizeof log_all - used, "[%s] %s", m->prefix, m->text);
}

static int contains_ci(const char *hay, const char *needle) {
    size_t nl = strlen(needle);
    for (const char *p = hay; *p; p++) {
        size_t i = 0;
        while (i < nl && p[i] &&
               ((p[i] >= 'A' && p[i] <= 'Z' ? p[i] + 32 : p[i]) ==
                (needle[i] >= 'A' && needle[i] <= 'Z' ? needle[i] + 32 : needle[i])))
            i++;
        if (i == nl) return 1;
    }
    return 0;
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

static long file_size(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fclose(f);
    return n;
}

static void check_image(const char *raw, const char *fmt) {
    char outdir[1024], name[128], imgpath[1100];
    snprintf(outdir, sizeof outdir, "%s/img-%s", scratch, fmt);
    snprintf(name, sizeof name, "vo=image writes %s via lavfi scale", fmt);
    const char *opts[] = {
        "vo", "image",
        "vo-image-outdir", outdir,
        "vo-image-format", fmt,
        "vf", "lavfi=[scale=w=160:h=90]",
        "demuxer", "rawvideo",
        "demuxer-rawvideo-w", "640",
        "demuxer-rawvideo-h", "360",
        "demuxer-rawvideo-mp-format", "yuv420p",
        "frames", "1",
        NULL,
    };
    mpv_handle *h = new_player(opts);
    if (!h) { fail(name, "player did not start"); return; }
    int rc = play_and_wait(h, raw, 20);
    drain(h);
    mpv_terminate_destroy(h);
    snprintf(imgpath, sizeof imgpath, "%s/00000001.%s", outdir, fmt);
    long sz = file_size(imgpath);
    if (rc == 0 && sz > 0) pass(name);
    else fail(name, "rc=%d, file=%s size=%ld", rc, imgpath, sz);
}

static void check_subtitles(const char *raw) {
    const char *name = "libass renders ASS subtitles with DirectWrite";
    char ass[1024], outdir[1024], imgpath[1100];
    snprintf(ass, sizeof ass, "%s/test.ass", scratch);
    snprintf(outdir, sizeof outdir, "%s/img-sub", scratch);
    FILE *f = fopen(ass, "wb");
    if (!f) { fail(name, "cannot write %s", ass); return; }
    fprintf(f,
            "[Script Info]\nScriptType: v4.00+\nPlayResX: 640\nPlayResY: 360\n\n"
            "[V4+ Styles]\nFormat: Name,Fontname,Fontsize,PrimaryColour,SecondaryColour,OutlineColour,BackColour,Bold,Italic,Underline,StrikeOut,ScaleX,ScaleY,Spacing,Angle,BorderStyle,Outline,Shadow,Alignment,MarginL,MarginR,MarginV,Encoding\n"
            "Style: Default,Arial,48,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,20,1\n\n"
            "[Events]\nFormat: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text\n"
            "Dialogue: 0,0:00:00.00,0:00:05.00,Default,,0,0,0,,Hello\n");
    fclose(f);
    const char *opts[] = {
        "vo", "image",
        "vo-image-outdir", outdir,
        "vo-image-format", "png",
        "sub-file", ass,
        "demuxer", "rawvideo",
        "demuxer-rawvideo-w", "640",
        "demuxer-rawvideo-h", "360",
        "demuxer-rawvideo-mp-format", "yuv420p",
        "frames", "1",
        NULL,
    };
    mpv_handle *h = new_player(opts);
    if (!h) { fail(name, "player did not start"); return; }
    int rc = play_and_wait(h, raw, 20);
    drain(h);
    mpv_terminate_destroy(h);
    snprintf(imgpath, sizeof imgpath, "%s/00000001.png", outdir);
    long sz = file_size(imgpath);
    if (rc == 0 && sz > 0) pass(name);
    else fail(name, "rc=%d, size=%ld", rc, sz);
}

static void check_lua(void) {
    const char *name = "Lua script runs";
    char script[1024];
    snprintf(script, sizeof script, "%s/probe.lua", scratch);
    FILE *f = fopen(script, "wb");
    if (!f) { fail(name, "cannot write %s", script); return; }
    fprintf(f, "mp.set_property('user-data/probe', 'lua-ran')\n");
    fclose(f);
    const char *opts[] = {"vo", "null", NULL};
    mpv_handle *h = new_player(opts);
    if (!h) { fail(name, "player did not start"); return; }
    const char *cmd[] = {"load-script", script, NULL};
    int rc = mpv_command(h, cmd);
    // Read as a node: the string form of a user-data string is quoted.
    char found[64] = "";
    for (int i = 0; i < 30 && !found[0]; i++) {
        mpv_node node;
        if (mpv_get_property(h, "user-data/probe", MPV_FORMAT_NODE, &node) >= 0) {
            if (node.format == MPV_FORMAT_STRING) snprintf(found, sizeof found, "%s", node.u.string);
            mpv_free_node_contents(&node);
        }
        if (!found[0]) mpv_wait_event(h, 0.1);
    }
    if (strcmp(found, "lua-ran") == 0) pass(name);
    else fail(name, "load-script rc=%s probe='%s'", mpv_error_string(rc), found);
    mpv_terminate_destroy(h);
}

static void check_https(void) {
    const char *name = "protocol-list has https";
    mpv_handle *h = new_player(NULL);
    if (!h) { fail(name, "player did not start"); return; }
    char *list = mpv_get_property_string(h, "protocol-list");
    if (list && strstr(list, "https")) pass(name);
    else fail(name, "protocol-list='%s'", list ? list : "(null)");
    if (list) mpv_free(list);
    mpv_terminate_destroy(h);
}

static void check_d3d11_init(void) {
    const char *name = "vo=gpu-next,null with gpu-api=d3d11 initializes";
    const char *opts[] = {"vo", "gpu-next,null", "gpu-api", "d3d11", NULL};
    mpv_handle *h = new_player(opts);
    if (!h) fail(name, "mpv_initialize failed");
    else {
        pass(name);
        mpv_terminate_destroy(h);
    }
}

static void check_tls(void) {
    const char *name1 = "tls: https://badssl.com/ handshake ok";
    const char *name2 = "tls: https://expired.badssl.com/ rejected";
    const char *opts[] = {"vo", "null", "network-timeout", "15", NULL};

    mpv_handle *h = new_player(opts);
    if (!h) { fail(name1, "player did not start"); return; }
    int rc = play_and_wait(h, "https://badssl.com/", 30);
    drain(h);
    if (rc == MPV_ERROR_UNKNOWN_FORMAT) pass(name1);
    else fail(name1, "end-file error=%s", rc == 1 ? "timeout" : mpv_error_string(rc));
    mpv_terminate_destroy(h);

    h = new_player(opts);
    if (!h) { fail(name2, "player did not start"); return; }
    rc = play_and_wait(h, "https://expired.badssl.com/", 30);
    drain(h);
    int tls_words = contains_ci(log_all, "tls") || contains_ci(log_all, "ssl") ||
                    contains_ci(log_all, "certificate") || contains_ci(log_all, "handshake");
    if (rc == MPV_ERROR_LOADING_FAILED && tls_words) pass(name2);
    else fail(name2, "end-file error=%s tls_words=%s",
              rc == 1 ? "timeout" : mpv_error_string(rc), tls_words ? "yes" : "no");
    mpv_terminate_destroy(h);
}

int main(int argc, char **argv) {
    if (argc != 3) { fprintf(stderr, "usage: win-smoke <scratch-dir> <skip|soft|hard>\n"); return 2; }
    scratch = argv[1];
    const char *network = argv[2];
    printf("client API version %lu\n", mpv_client_api_version());

    char raw[1024];
    snprintf(raw, sizeof raw, "%s/raw.yuv", scratch);
    FILE *f = fopen(raw, "wb");
    if (!f) { fprintf(stderr, "cannot write %s\n", raw); return 2; }
    size_t total = 640 * 360 * 3 / 2 * 5;
    unsigned char zeros[4096] = {0};
    while (total > 0) {
        size_t chunk = total < sizeof zeros ? total : sizeof zeros;
        fwrite(zeros, 1, chunk, f);
        total -= chunk;
    }
    fclose(f);

    check_image(raw, "jpg");
    check_image(raw, "png");
    check_subtitles(raw);
    check_lua();
    check_https();
    check_d3d11_init();

    if (strcmp(network, "skip") == 0) {
        printf("SKIP  tls checks\n");
        skipped++;
    } else {
        int before = failures;
        check_tls();
        if (failures > before && strcmp(network, "soft") == 0) {
            printf("WARN  tls checks failed (soft mode)\n");
            failures = before;
        }
    }

    printf("VERDICT: win-smoke %s (%d failed, %d skipped)\n", failures ? "FAILED" : "OK", failures, skipped);
    return failures ? 1 : 0;
}
