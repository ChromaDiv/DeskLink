// desklink-stream: shows one X display over stdin/stdout (normally an SSH channel).
//
//   desklink-stream :20           stream the display
//   desklink-stream wayland       stream the GNOME Wayland session of this user
//   desklink-stream --probe :20   print one JSON line about it
//   desklink-stream --resize 1920x1080 :20
//   desklink-stream --selftest
//
// Every message is [u32 length][u8 type][payload], big endian; length counts the payload only.
// Moving areas are sent as H.264. Areas that hold still are re-sent as exact pixels ("L"), and small
// changes such as typing skip the video altogether, so text is never left smeared.
// The viewer keeps a canvas and only copies the rectangles each message names.
#define _GNU_SOURCE
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/XShm.h>
#include <X11/extensions/XTest.h>
#include <X11/extensions/Xdamage.h>
#include <X11/extensions/Xfixes.h>
#include <X11/extensions/Xrandr.h>
#include <arpa/inet.h>
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <libavcodec/avcodec.h>
#include <libavutil/opt.h>
#include <opus/opus.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ipc.h>
#include <sys/shm.h>
#include <time.h>
#include <unistd.h>
#include <zlib.h>

#define VERSION 2
#define TILE 64
#define MAXMSG (64u << 20)
#define MIN(a, b) ((a) < (b) ? (a) : (b))
#define MAX(a, b) ((a) > (b) ? (a) : (b))

static int out_fd = 1, wake_fd[2];
static const char *dpy_name;
static bool wl; // the main screen is a Wayland session: see wayland.c
static atomic_bool running = true, want_key, want_audio = true, lossless = true, remake;
static atomic_int quality = 70, max_fps = 60, max_kbps = 40000, want_mon = -1;
static atomic_uint want_size; // w << 16 | h

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static void wake(void) { if (write(wake_fd[1], "", 1) < 0) {} }
static void stop(void) { running = false; wake(); }
static void *xmalloc(size_t n) { void *p = calloc(1, n ? n : 1); if (!p) { perror("desklink"); exit(1); } return p; }
static void p16(uint8_t *p, unsigned v) { p[0] = v >> 8; p[1] = v; }
static void p32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }
static unsigned g16(const uint8_t *p) { return p[0] << 8 | p[1]; }
static uint32_t g32(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }

// ---- messages

static pthread_mutex_t out_lock = PTHREAD_MUTEX_INITIALIZER;

static bool put(const void *b, size_t n) {
    const uint8_t *p = b;
    while (n) {
        ssize_t r = write(out_fd, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) { stop(); return false; }
        p += r; n -= r;
    }
    return true;
}

static void send2(char type, const void *a, size_t an, const void *b, size_t bn) {
    uint8_t h[5]; p32(h, an + bn); h[4] = type;
    pthread_mutex_lock(&out_lock);
    if (put(h, 5) && put(a, an)) put(b, bn);
    pthread_mutex_unlock(&out_lock);
}
static void send1(char type, const void *a, size_t n) { send2(type, a, n, NULL, 0); }

static bool get(void *b, size_t n) {
    uint8_t *p = b;
    while (n) {
        ssize_t r = read(0, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return false;
        p += r; n -= r;
    }
    return true;
}

// ---- how much may be on its way: grows while the link keeps up, shrinks as soon as a queue builds

static struct {
    pthread_mutex_t lock;
    struct { uint32_t seq, bytes; double at; } sent[4096];
    unsigned head, tail;
    uint32_t seq;
    double window, inflight, min_rtt, min_at, cut_at;
} flow = { .lock = PTHREAD_MUTEX_INITIALIZER, .window = 256e3, .min_rtt = 9 };

static uint32_t flow_send(uint32_t bytes) {
    pthread_mutex_lock(&flow.lock);
    uint32_t s = ++flow.seq;
    unsigned i = flow.head++ % 4096;
    flow.sent[i].seq = s; flow.sent[i].bytes = bytes; flow.sent[i].at = now();
    flow.inflight += bytes;
    pthread_mutex_unlock(&flow.lock);
    return s;
}

static void flow_ack(uint32_t seq) {
    pthread_mutex_lock(&flow.lock);
    double t = now();
    while (flow.tail != flow.head && (int32_t)(seq - flow.sent[flow.tail % 4096].seq) >= 0) {
        unsigned i = flow.tail++ % 4096;
        double rtt = t - flow.sent[i].at, bytes = flow.sent[i].bytes;
        bool limited = flow.inflight > flow.window * 0.5;
        flow.inflight -= bytes;
        if (rtt < flow.min_rtt || t - flow.min_at > 30) { flow.min_rtt = rtt; flow.min_at = t; }
        double queue = rtt - flow.min_rtt;
        if (queue > 0.1 && t - flow.cut_at > MAX(rtt, 0.05)) { flow.window *= 0.8; flow.cut_at = t; }
        else if (queue < 0.05 && limited) flow.window += bytes;
        flow.window = MIN(MAX(flow.window, 64e3), 32e6);
    }
    pthread_mutex_unlock(&flow.lock);
    wake();
}

static bool flow_open(double *rate) {
    pthread_mutex_lock(&flow.lock);
    bool ok = flow.inflight < flow.window && flow.head - flow.tail < 4000;
    if (rate) *rate = flow.window / MAX(flow.min_rtt, 0.02); // bytes per second the link has shown it can take
    pthread_mutex_unlock(&flow.lock);
    return ok;
}

// ---- screen

static struct {
    Display *d; Window root;
    XShmSegmentInfo shm; XImage *img;
    int rw, rh;                 // whole X screen
    int x, y, w, h;             // the part being shown
    int tw, th;                 // that part, in tiles
    uint32_t *pix;              // last picture sent or about to be sent
    uint8_t *hit, *dirty, *soft; // per tile: X says it changed / must be sent / was sent as video only
    AVFrame *yuv;
    AVCodecContext *enc; AVPacket *pkt;
    int enc_q, enc_kbps;
} S;

static int x_error(Display *d, XErrorEvent *e) { (void)d; (void)e; return 0; }
static int x_io_error(Display *d) { (void)d; _exit(0); } // the desktop session ended

// BT.709 video range, only for the tiles that changed.
static void to_yuv(int tx, int ty) {
    int x0 = tx * TILE, y0 = ty * TILE;
    int x1 = MIN(x0 + TILE, S.yuv->width), y1 = MIN(y0 + TILE, S.yuv->height);
    for (int y = y0; y < y1; y++) {
        const uint32_t *s = S.pix + (size_t)MIN(y, S.h - 1) * S.w;
        uint8_t *Y = S.yuv->data[0] + (size_t)y * S.yuv->linesize[0];
        for (int x = x0; x < x1; x++) {
            uint32_t p = s[MIN(x, S.w - 1)];
            int r = p >> 16 & 255, g = p >> 8 & 255, b = p & 255;
            Y[x] = (11966 * r + 40254 * g + 4064 * b + (16 << 16) + 32768) >> 16;
        }
    }
    for (int y = y0; y < y1; y += 2) {
        const uint32_t *a = S.pix + (size_t)y * S.w, *c = S.pix + (size_t)MIN(y + 1, S.h - 1) * S.w;
        uint8_t *U = S.yuv->data[1] + (size_t)(y / 2) * S.yuv->linesize[1];
        uint8_t *V = S.yuv->data[2] + (size_t)(y / 2) * S.yuv->linesize[2];
        for (int x = x0; x < x1; x += 2) {
            int x2 = MIN(x + 1, S.w - 1);
            uint32_t q[4] = { a[x], a[x2], c[x], c[x2] };
            int r = 0, g = 0, b = 0;
            for (int i = 0; i < 4; i++) { r += q[i] >> 16 & 255; g += q[i] >> 8 & 255; b += q[i] & 255; }
            U[x / 2] = (-6596 * r - 22189 * g + 28784 * b + (128 << 18) + (1 << 17)) >> 18;
            V[x / 2] = (28784 * r - 26145 * g - 2639 * b + (128 << 18) + (1 << 17)) >> 18;
        }
    }
}

static void enc_close(void) { avcodec_free_context(&S.enc); av_packet_free(&S.pkt); }

static bool enc_try(const char *name, int kbps) {
    const AVCodec *c = avcodec_find_encoder_by_name(name);
    if (!c) return false;
    AVCodecContext *e = avcodec_alloc_context3(c);
    if (!e) return false;
    e->width = S.yuv->width; e->height = S.yuv->height;
    e->pix_fmt = AV_PIX_FMT_YUV420P;
    e->time_base = (AVRational){ 1, 60 }; e->framerate = (AVRational){ 60, 1 };
    e->gop_size = 1 << 28; e->max_b_frames = 0;
    e->color_range = AVCOL_RANGE_MPEG; e->colorspace = AVCOL_SPC_BT709;
    e->color_primaries = AVCOL_PRI_BT709; e->color_trc = AVCOL_TRC_BT709;
    e->rc_max_rate = kbps * 1000LL; e->rc_buffer_size = kbps * 1000 / 5;
    int q = 36 - S.enc_q / 5; // quality 0…100 → 36…16
    if (strstr(name, "nvenc")) {
        av_opt_set(e->priv_data, "preset", "p2", 0); av_opt_set(e->priv_data, "tune", "ull", 0);
        av_opt_set(e->priv_data, "zerolatency", "1", 0); av_opt_set(e->priv_data, "forced-idr", "1", 0);
        av_opt_set(e->priv_data, "rc", "vbr", 0); av_opt_set_double(e->priv_data, "cq", q, 0);
        e->bit_rate = kbps * 1000LL;
    } else {
        long n = sysconf(_SC_NPROCESSORS_ONLN);
        e->thread_count = MIN(MAX(n, 1), 8);
        av_opt_set(e->priv_data, "preset", n >= 12 ? "veryfast" : n >= 6 ? "superfast" : "ultrafast", 0);
        av_opt_set(e->priv_data, "tune", "zerolatency", 0);
        av_opt_set(e->priv_data, "forced-idr", "1", 0);
        av_opt_set(e->priv_data, "x264-params", "keyint=infinite:scenecut=0", 0);
        av_opt_set_double(e->priv_data, "crf", q, 0);
    }
    if (avcodec_open2(e, c, NULL) < 0) { avcodec_free_context(&e); return false; }
    S.enc = e; S.pkt = av_packet_alloc(); S.enc_kbps = kbps;
    return true;
}

static bool no_nvenc;
static void enc_open(int kbps) {
    enc_close();
    S.enc_q = quality;
    if (!no_nvenc && enc_try("h264_nvenc", kbps)) return;
    no_nvenc = true;
    if (!enc_try("libx264", kbps)) { fprintf(stderr, "desklink: no H.264 encoder\n"); exit(1); }
}

#ifdef WAYLAND
#include "wayland.c"
#else
static struct { pthread_mutex_t lock; uint32_t *pix; int w, h; atomic_bool fresh, again; } W;
static int wl_probe(void) { return 1; }
static bool wl_start(void) { fprintf(stderr, "desklink: run Set up again to add Wayland support\n"); return false; }
static bool wl_open(void) { return false; }
static void wl_close(void) {}
static void wl_hello(void) {}
static void wl_resize(int w, int h) { (void)w; (void)h; }
static void wl_key(unsigned c, bool on) { (void)c; (void)on; }
static void wl_motion(int x, int y) { (void)x; (void)y; }
static void wl_button(unsigned b, bool on) { (void)b; (void)on; }
static void wl_wheel(int dx, int dy) { (void)dx; (void)dy; }
static void wl_type(uint32_t s) { (void)s; }
#endif

static void all(uint8_t *map) { memset(map, 1, (size_t)S.tw * S.th); }

static void send_hello(void) {
    if (wl) { wl_hello(); return; }
    char b[8192]; int n = 0, nm = 0;
    XRRMonitorInfo *m = XRRGetMonitors(S.d, S.root, True, &nm);
    n += snprintf(b + n, sizeof b - n, "{\"version\":%d,\"display\":\"%s\",\"encoder\":\"%s\",\"monitors\":[", VERSION, dpy_name,
                  S.enc ? S.enc->codec->name : "");
    for (int i = 0; i < nm && i < 16; i++)
        n += snprintf(b + n, sizeof b - n, "%s[%d,%d,%d,%d]", i ? "," : "", m[i].x, m[i].y, m[i].width, m[i].height);
    if (m) XRRFreeMonitors(m);
    n += snprintf(b + n, sizeof b - n, "],\"modes\":[");
    XRRScreenResources *r = XRRGetScreenResourcesCurrent(S.d, S.root);
    bool any = false, virt = false;
    if (r) {
        XRROutputInfo *o = r->noutput ? XRRGetOutputInfo(S.d, r, r->outputs[0]) : NULL;
        if (o) {
            virt = !strcmp(o->name, "screen"); // Xvfb, which takes any size
            int lw = 0, lh = 0;
            for (int i = 0; i < o->nmode && n < 7000; i++) for (int j = 0; j < r->nmode; j++)
                if (r->modes[j].id == o->modes[i] && ((int)r->modes[j].width != lw || (int)r->modes[j].height != lh)) {
                    lw = r->modes[j].width; lh = r->modes[j].height;
                    n += snprintf(b + n, sizeof b - n, "%s[%d,%d]", any ? "," : "", lw, lh); any = true;
                }
            XRRFreeOutputInfo(o);
        }
        XRRFreeScreenResources(r);
    }
    n += snprintf(b + n, sizeof b - n, "],\"anySize\":%s,\"monitor\":%d}", virt ? "true" : "false", want_mon);
    send1('H', b, n);
}

static void x_setup(void) {
    if (S.img) {
        XShmDetach(S.d, &S.shm); XSync(S.d, False);
        S.img->data = NULL; XDestroyImage(S.img); shmdt(S.shm.shmaddr); S.img = NULL;
    }
    XWindowAttributes a; XGetWindowAttributes(S.d, S.root, &a);
    S.rw = a.width; S.rh = a.height;
    S.x = S.y = 0; S.w = S.rw; S.h = S.rh;
    int nm = 0; XRRMonitorInfo *m = XRRGetMonitors(S.d, S.root, True, &nm);
    if (want_mon >= 0 && want_mon < nm) {
        XRRMonitorInfo *k = &m[want_mon];
        if (k->x >= 0 && k->y >= 0 && k->width > 0 && k->height > 0 && k->x + k->width <= S.rw && k->y + k->height <= S.rh)
            { S.x = k->x; S.y = k->y; S.w = k->width; S.h = k->height; }
    } else want_mon = -1;
    if (m) XRRFreeMonitors(m);

    S.img = XShmCreateImage(S.d, a.visual, a.depth, ZPixmap, NULL, &S.shm, S.w, S.h);
    if (!S.img || S.img->bits_per_pixel != 32) { fprintf(stderr, "desklink: this display is not 24-bit colour\n"); exit(1); }
    S.shm.shmid = shmget(IPC_PRIVATE, (size_t)S.img->bytes_per_line * S.h, IPC_CREAT | 0600);
    if (S.shm.shmid < 0 || (S.shm.shmaddr = shmat(S.shm.shmid, NULL, 0)) == (void *)-1) { perror("desklink: shared memory"); exit(1); }
    S.img->data = S.shm.shmaddr; S.shm.readOnly = False;
    XShmAttach(S.d, &S.shm); XSync(S.d, False);
    shmctl(S.shm.shmid, IPC_RMID, NULL);
}

static void screen_setup(void) {
    if (wl) { pthread_mutex_lock(&W.lock); S.w = W.w; S.h = W.h; pthread_mutex_unlock(&W.lock); }
    else x_setup();
    S.tw = (S.w + TILE - 1) / TILE; S.th = (S.h + TILE - 1) / TILE;
    free(S.pix); free(S.hit); free(S.dirty); free(S.soft);
    S.pix = xmalloc((size_t)S.w * S.h * 4);
    S.hit = xmalloc((size_t)S.tw * S.th); S.dirty = xmalloc((size_t)S.tw * S.th); S.soft = xmalloc((size_t)S.tw * S.th);
    av_frame_free(&S.yuv);
    S.yuv = av_frame_alloc();
    S.yuv->format = AV_PIX_FMT_YUV420P; S.yuv->width = (S.w + 1) & ~1; S.yuv->height = (S.h + 1) & ~1;
    S.yuv->color_range = AVCOL_RANGE_MPEG; S.yuv->colorspace = AVCOL_SPC_BT709;
    if (av_frame_get_buffer(S.yuv, 0) < 0) { fprintf(stderr, "desklink: out of memory\n"); exit(1); }
    enc_open(S.enc_kbps ? S.enc_kbps : 8000);
    uint8_t sz[4]; p16(sz, S.w); p16(sz + 2, S.h);
    send1('S', sz, 4);
    send_hello();
    all(S.hit); all(S.dirty);
}

// Reads the changed rows and keeps only tiles whose pixels really differ.
static void capture(void) {
    int y0 = S.th, y1 = -1;
    for (int i = 0; i < S.tw * S.th; i++) if (S.hit[i]) { int r = i / S.tw; y0 = MIN(y0, r); y1 = MAX(y1, r); }
    if (y1 < 0) return;
    int py = y0 * TILE, ph = MIN((y1 + 1) * TILE, S.h) - py, stride = wl ? S.w * 4 : S.img->bytes_per_line;
    char *base;
    if (wl) {
        pthread_mutex_lock(&W.lock);
        if (W.w != S.w || W.h != S.h) { pthread_mutex_unlock(&W.lock); return; } // about to be set up again
        base = (char *)W.pix;
    } else {
    S.img->height = ph; S.img->data = S.shm.shmaddr + (size_t)py * stride;
    Status ok = XShmGetImage(S.d, S.root, S.img, S.x, S.y + py, AllPlanes);
    S.img->height = S.h; S.img->data = S.shm.shmaddr;
    if (!ok) return;
    base = S.shm.shmaddr;
    }
    for (int ty = y0; ty <= y1; ty++) for (int tx = 0; tx < S.tw; tx++) {
        int i = ty * S.tw + tx;
        if (!S.hit[i]) continue;
        S.hit[i] = 0;
        int x = tx * TILE, n = MIN(TILE, S.w - x) * 4, yy = MIN((ty + 1) * TILE, S.h);
        bool diff = false;
        for (int y = ty * TILE; y < yy; y++) {
            char *src = base + (size_t)y * stride + x * 4, *dst = (char *)(S.pix + (size_t)y * S.w + x);
            if (diff || memcmp(src, dst, n)) { diff = true; memcpy(dst, src, n); }
        }
        if (diff || S.dirty[i]) { S.dirty[i] = 1; to_yuv(tx, ty); }
    }
    if (wl) pthread_mutex_unlock(&W.lock);
}

// One horizontal run of tiles as exact pixels. Returns the bytes sent.
static uint32_t send_exact(int tx, int ty, int run) {
    static uint8_t *raw, *z; static uLongf cap;
    if (!raw) { cap = compressBound(8 * TILE * TILE * 4); raw = xmalloc(8 * TILE * TILE * 4); z = xmalloc(cap); }
    int x = tx * TILE, y = ty * TILE, w = MIN(run * TILE, S.w - x), h = MIN(TILE, S.h - y);
    for (int r = 0; r < h; r++) {
        uint32_t *o = (uint32_t *)raw + (size_t)r * w; const uint32_t *s = S.pix + (size_t)(y + r) * S.w + x;
        for (int c = 0; c < w; c++) o[c] = s[c] | 0xff000000u;
    }
    uLongf n = cap;
    compress2(z, &n, raw, (uLong)w * h * 4, 1);
    uint8_t hd[12];
    p32(hd, flow_send(n)); p16(hd + 4, x); p16(hd + 6, y); p16(hd + 8, w); p16(hd + 10, h);
    send2('L', hd, 12, z, n);
    return n;
}

static uint32_t send_runs(uint8_t *map, bool until_full) {
    uint32_t total = 0;
    for (int ty = 0; ty < S.th; ty++) for (int tx = 0; tx < S.tw; tx++) {
        if (!map[ty * S.tw + tx]) continue;
        int run = 0;
        while (run < 8 && tx + run < S.tw && map[ty * S.tw + tx + run]) {
            S.dirty[ty * S.tw + tx + run] = 0; S.soft[ty * S.tw + tx + run] = 0; run++;
        }
        total += send_exact(tx, ty, run);
        tx += run - 1;
        if (until_full && (!flow_open(NULL) || (wl ? W.fresh : XPending(S.d)))) return total; // new changes come first
    }
    return total;
}

static void send_video(bool key) {
    static int64_t pts;
    if (key) all(S.dirty);
    S.yuv->pts = pts++;
    S.yuv->pict_type = key ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
    if (avcodec_send_frame(S.enc, S.yuv) < 0 || avcodec_receive_packet(S.enc, S.pkt) < 0) {
        no_nvenc = true; enc_open(S.enc_kbps); want_key = true; return; // tiles stay dirty and go out next round
    }
    // changed tiles as rectangles, one per horizontal run
    static uint8_t *hd; static int cap;
    if (cap < S.tw * S.th) { free(hd); cap = S.tw * S.th; hd = xmalloc(8 + (size_t)cap * 8); }
    int n = 0;
    for (int ty = 0; ty < S.th; ty++) for (int tx = 0; tx < S.tw; tx++) {
        int i = ty * S.tw + tx, run = 0;
        while (tx + run < S.tw && S.dirty[i + run]) { S.dirty[i + run] = 0; S.soft[i + run] = 1; run++; }
        if (!run) continue;
        uint8_t *r = hd + 8 + n++ * 8;
        int x = tx * TILE, y = ty * TILE;
        p16(r, x); p16(r + 2, y); p16(r + 4, MIN(run * TILE, S.w - x)); p16(r + 6, MIN(TILE, S.h - y));
        tx += run;
    }
    p32(hd, flow_send(S.pkt->size));
    p16(hd + 4, n); hd[6] = !!(S.pkt->flags & AV_PKT_FLAG_KEY); hd[7] = 0;
    send2('V', hd, 8 + (size_t)n * 8, S.pkt->data, S.pkt->size);
    av_packet_unref(S.pkt);
}

static void send_cursor(void) {
    XFixesCursorImage *c = XFixesGetCursorImage(S.d);
    if (!c) return;
    if (c->width <= 256 && c->height <= 256) {
        size_t n = (size_t)c->width * c->height;
        uint8_t *b = xmalloc(8 + n * 4);
        p16(b, c->width); p16(b + 2, c->height); p16(b + 4, c->xhot); p16(b + 6, c->yhot);
        for (size_t i = 0; i < n; i++) { // premultiplied RGBA
            unsigned long p = c->pixels[i]; uint8_t *o = b + 8 + i * 4;
            o[0] = p >> 16; o[1] = p >> 8; o[2] = p; o[3] = p >> 24;
        }
        send1('C', b, 8 + n * 4); free(b);
    }
    XFree(c);
}

static void resize(int w, int h) {
    if (w < 320 || h < 200 || w > 8192 || h > 8192) return;
    if (wl) { wl_resize(w, h); return; }
    XRRScreenResources *r = XRRGetScreenResourcesCurrent(S.d, S.root);
    if (!r || !r->noutput || !r->ncrtc) return;
    XRROutputInfo *o = XRRGetOutputInfo(S.d, r, r->outputs[0]);
    RRMode mode = None;
    for (int i = 0; o && i < o->nmode; i++) for (int j = 0; j < r->nmode; j++)
        if (r->modes[j].id == o->modes[i] && (int)r->modes[j].width == w && (int)r->modes[j].height == h) mode = o->modes[i];
    if (!mode && o && !strcmp(o->name, "screen")) { // a virtual desktop takes any size up to the one it was started with
        int maxw, maxh, minw, minh; XRRGetScreenSizeRange(S.d, S.root, &minw, &minh, &maxw, &maxh);
        w = MIN(w, maxw); h = MIN(h, maxh);
        char name[32]; int n = snprintf(name, sizeof name, "%dx%d", w, h);
        XRRModeInfo mi = { .width = w, .height = h, .hTotal = w, .vTotal = h, .hSyncStart = w, .hSyncEnd = w,
                           .vSyncStart = h, .vSyncEnd = h, .dotClock = (unsigned long)w * h * 60, .name = name, .nameLength = n };
        mode = XRRCreateMode(S.d, S.root, &mi);
        if (mode) XRRAddOutputMode(S.d, r->outputs[0], mode);
    }
    if (mode) {
        XRRCrtcInfo *c = XRRGetCrtcInfo(S.d, r, r->crtcs[0]);
        XGrabServer(S.d);
        bool one = r->noutput == 1 || !o->crtc;
        if (one) {
            XRRSetCrtcConfig(S.d, r, r->crtcs[0], CurrentTime, 0, 0, None, RR_Rotate_0, NULL, 0);
            XRRSetScreenSize(S.d, S.root, w, h, w * 254 / 960, h * 254 / 960);
        }
        XRRSetCrtcConfig(S.d, r, r->crtcs[0], CurrentTime, c ? c->x : 0, c ? c->y : 0, mode, RR_Rotate_0, r->outputs, 1);
        XUngrabServer(S.d); XSync(S.d, False);
        if (c) XRRFreeCrtcInfo(c);
    }
    if (o) XRRFreeOutputInfo(o);
    XRRFreeScreenResources(r);
}

static int damage_ev, fixes_ev, rr_ev;
static Damage dmg;
static XserverRegion region;

static void x_watch(void) {
    int err;
    if (!XShmQueryExtension(S.d) || !XDamageQueryExtension(S.d, &damage_ev, &err) || !XFixesQueryExtension(S.d, &fixes_ev, &err)
        || !XRRQueryExtension(S.d, &rr_ev, &err)) { fprintf(stderr, "desklink: this display lacks SHM, DAMAGE, XFIXES or RANDR\n"); exit(1); }
    int ma, mi; XFixesQueryVersion(S.d, &ma, &mi); XDamageQueryVersion(S.d, &ma, &mi);
    dmg = XDamageCreate(S.d, S.root, XDamageReportNonEmpty);
    region = XFixesCreateRegion(S.d, NULL, 0);
    XFixesSelectCursorInput(S.d, S.root, XFixesDisplayCursorNotifyMask);
    XRRSelectInput(S.d, S.root, RRScreenChangeNotifyMask);
}

static void x_events(void) {
    while (XPending(S.d)) {
        XEvent e; XNextEvent(S.d, &e);
        if (e.type == damage_ev + XDamageNotify) {
            XDamageSubtract(S.d, dmg, None, region);
            int n = 0; XRectangle *r = XFixesFetchRegion(S.d, region, &n);
            for (int i = 0; i < n; i++) {
                int x0 = MAX(r[i].x - S.x, 0), y0 = MAX(r[i].y - S.y, 0);
                int x1 = MIN(r[i].x - S.x + r[i].width, S.w), y1 = MIN(r[i].y - S.y + r[i].height, S.h);
                if (x0 >= x1 || y0 >= y1) continue;
                for (int ty = y0 / TILE; ty <= (y1 - 1) / TILE; ty++)
                    memset(S.hit + ty * S.tw + x0 / TILE, 1, (x1 - 1) / TILE - x0 / TILE + 1);
            }
            if (r) XFree(r);
        } else if (e.type == fixes_ev + XFixesCursorNotify) send_cursor();
        else if (e.type == rr_ev + RRScreenChangeNotify) { XRRUpdateConfiguration(&e); remake = true; }
    }
}

static void stream(void) {
    if (!wl) x_watch();
    screen_setup();
    if (!wl) send_cursor();

    double next = 0, changed = now(), scan = 0, exact_at = now(), exact_bytes = 0;
    while (running) {
        double t = now();
        if (!wl) x_events();
        else {
            if (atomic_exchange(&W.again, false)) { wl_close(); if (!wl_open()) exit(1); }
            if (atomic_exchange(&W.fresh, false)) all(S.hit); // capture() finds what really changed
        }
        unsigned ws = atomic_exchange(&want_size, 0);
        if (ws) resize(ws >> 16, ws & 0xffff);
        if (atomic_exchange(&remake, false)) screen_setup(); // size or monitor changed
        if (t - scan > 1) { all(S.hit); scan = t; } // some drivers miss changes: compare everything once a second

        double rate = 0; bool open = flow_open(&rate);
        if (open && t >= next) {
            capture();
            int n = 0, soft = 0;
            for (int i = 0; i < S.tw * S.th; i++) { n += S.dirty[i]; soft += S.soft[i]; }
            exact_bytes *= MAX(0, 1 - (t - exact_at)); exact_at = t; // roughly the last second
            bool key = atomic_exchange(&want_key, false);
            if (n || key) {
                changed = t; next = t + 1.0 / max_fps;
                if (!key && lossless && n <= 16 && exact_bytes < rate / 4) exact_bytes += send_runs(S.dirty, false);
                else {
                    int kbps = MIN(MAX((int)(rate * 8 / 1000 * 0.8), 1000), max_kbps);
                    if (S.enc_q != quality) { enc_open(kbps); key = true; }
                    else if (abs(kbps - S.enc_kbps) > S.enc_kbps / 5) {
                        S.enc->rc_max_rate = kbps * 1000LL; S.enc->rc_buffer_size = kbps * 1000 / 5; // x264 takes this live
                        if (S.enc->bit_rate) S.enc->bit_rate = kbps * 1000LL;
                        S.enc_kbps = kbps;
                    }
                    send_video(key);
                }
            } else if (soft && lossless && t - changed > 0.12) send_runs(S.soft, true);
        }
        bool pending = false, hit = false;
        for (int i = 0; i < S.tw * S.th; i++) { pending |= S.dirty[i] || (lossless && S.soft[i]); hit |= S.hit[i]; }
        if (!wl && XPending(S.d)) continue;
        // Blocked by the link: an ack wakes us. Otherwise wait for the next frame slot, refinement or scan.
        double wait = !flow_open(NULL) ? 0.25 : hit ? next - now() : pending ? MAX(next, changed + 0.121) - now() : scan + 1.01 - now();
        struct pollfd p[2] = { { wl ? -1 : ConnectionNumber(S.d), POLLIN, 0 }, { wake_fd[0], POLLIN, 0 } };
        poll(p, 2, wait <= 0 ? 0 : (int)(wait * 1000) + 1);
        if (p[1].revents) { char b[256]; if (read(wake_fd[0], b, sizeof b) < 0) {} }
    }
}

// ---- clipboard (xclip handles large transfers and stays behind to serve what we set)

static pthread_mutex_t clip_lock = PTHREAD_MUTEX_INITIALIZER;
static uLong clip_seen; // checksum of the last content that crossed, so it doesn't bounce back

static void clip_set(const char *target, const uint8_t *b, size_t n) {
    char cmd[128]; snprintf(cmd, sizeof cmd, "xclip -i -selection clipboard -t %s >/dev/null 2>&1", target);
    pthread_mutex_lock(&clip_lock); clip_seen = crc32(n, b, n); pthread_mutex_unlock(&clip_lock);
    FILE *f = popen(cmd, "we");
    if (f) { fwrite(b, 1, n, f); pclose(f); }
}

static uint8_t *run_read(const char *cmd, size_t *len) {
    FILE *f = popen(cmd, "re"); *len = 0;
    if (!f) return NULL;
    size_t cap = 1 << 16; uint8_t *b = xmalloc(cap + 1); size_t r;
    while ((r = fread(b + *len, 1, cap - *len, f)) > 0) {
        *len += r;
        if (*len == cap) { cap *= 2; if (cap > MAXMSG || !(b = realloc(b, cap + 1))) { pclose(f); *len = 0; return NULL; } }
    }
    pclose(f); b[*len] = 0;
    return b;
}

static void *clip_thread(void *u) {
    (void)u;
    Display *d = XOpenDisplay(wl ? NULL : dpy_name); int ev, err; // Wayland: GNOME keeps Xwayland's clipboard the same as its own
    if (!d || !XFixesQueryExtension(d, &ev, &err)) return NULL;
    XFixesSelectSelectionInput(d, DefaultRootWindow(d), XInternAtom(d, "CLIPBOARD", False), XFixesSetSelectionOwnerNotifyMask);
    while (running) {
        XEvent e; XNextEvent(d, &e);
        if (e.type != ev + XFixesSelectionNotify) continue;
        usleep(30000); // let the owner settle; programs often claim the clipboard twice
        while (XPending(d)) XNextEvent(d, &e);
        size_t n; uint8_t *t = run_read("timeout 3 xclip -o -selection clipboard -t TARGETS 2>/dev/null", &n);
        if (!t) continue;
        bool text = strstr((char *)t, "UTF8_STRING"), png = strstr((char *)t, "image/png"); free(t);
        if (!text && !png) continue;
        t = run_read(text ? "timeout 10 xclip -o -selection clipboard -t UTF8_STRING 2>/dev/null"
                          : "timeout 20 xclip -o -selection clipboard -t image/png 2>/dev/null", &n);
        if (!t) continue;
        uLong c = crc32(n, t, n);
        pthread_mutex_lock(&clip_lock); bool fresh = c != clip_seen; clip_seen = c; pthread_mutex_unlock(&clip_lock);
        if (n && fresh) send1(text ? 'T' : 'I', t, n);
        free(t);
    }
    return NULL;
}

// ---- sound

static void *audio_thread(void *u) {
    (void)u; int err;
    OpusEncoder *o = opus_encoder_create(48000, 2, OPUS_APPLICATION_AUDIO, &err);
    if (!o) return NULL;
    opus_encoder_ctl(o, OPUS_SET_BITRATE(128000)); opus_encoder_ctl(o, OPUS_SET_COMPLEXITY(5));
    while (running) {
        if (!want_audio) { usleep(200000); continue; }
        FILE *f = popen("exec parec --format=s16le --rate=48000 --channels=2 --latency-msec=20 -d @DEFAULT_MONITOR@ 2>/dev/null", "re");
        if (!f) return NULL;
        int16_t pcm[960 * 2]; uint8_t pkt[1500]; int quiet = 0;
        while (running && want_audio && fread(pcm, sizeof pcm, 1, f) == 1) {
            bool silent = true;
            for (int i = 0; i < 960 * 2 && silent; i++) silent = pcm[i] == 0;
            quiet = silent ? quiet + 1 : 0;
            if (quiet > 10) continue; // nothing playing costs nothing
            int n = opus_encode(o, pcm, 960, pkt, sizeof pkt);
            if (n > 0) send1('A', pkt, n);
        }
        int fd = fileno(f); close(fd); // parec stops at its next write
        for (int i = 0; i < 25 && running; i++) usleep(200000); // no sound server yet, or turned off: look again later
    }
    return NULL;
}

static FILE *mic;
static void mic_packet(const uint8_t *b, int n) {
    static OpusDecoder *o; int err;
    if (!n) { if (mic) { pclose(mic); mic = NULL; if (system("pactl unload-module module-remap-source; pactl unload-module module-null-sink sink_name=desklink_mic") < 0) {} } return; }
    if (!mic) {
        if (system("pactl list short sinks | grep -q desklink_mic || { pactl load-module module-null-sink sink_name=desklink_mic sink_properties=device.description=DeskLinkMic;"
                   " pactl load-module module-remap-source master=desklink_mic.monitor source_name=desklink source_properties=device.description=DeskLink-Microphone;"
                   " pactl set-default-source desklink; } >/dev/null 2>&1") < 0) return;
        if (!o) o = opus_decoder_create(48000, 1, &err);
        mic = popen("exec pacat --format=s16le --rate=48000 --channels=1 --latency-msec=40 -d desklink_mic >/dev/null 2>&1", "we");
        if (!mic || !o) return;
    }
    int16_t pcm[5760]; int k = opus_decode(o, b, n, pcm, 5760, 0);
    if (k > 0) { fwrite(pcm, 2, k, mic); fflush(mic); }
}

// ---- input

static Display *I;
static uint8_t down[256], btn[16];

static void key(unsigned code, bool on) {
    if (code < 8 || code > 255 || (on && down[code]) || (!on && !down[code])) return;
    down[code] = on;
    wl ? wl_key(code - 8, on) : (void)XTestFakeKeyEvent(I, code, on, 0);
}
static void button(unsigned b, bool on) {
    if (b < 1 || b > 9) return;
    btn[b] = on;
    wl ? wl_button(b, on) : (void)XTestFakeButtonEvent(I, b, on, 0);
}
static void move_to(int x, int y) {
    x = MIN(x, S.w - 1); y = MIN(y, S.h - 1);
    if (wl) wl_motion(x, y); else { XTestFakeMotionEvent(I, -1, S.x + x, S.y + y, 0); XFlush(I); }
}
static void flush(void) { if (!wl) XFlush(I); }
static void release_all(void) {
    for (int i = 8; i < 256; i++) key(i, false);
    for (int i = 1; i < 10; i++) if (btn[i]) button(i, false);
    flush();
}

// Types a character whatever the remote keyboard layout is, by lending it an unused key.
static void type_char(uint32_t u) {
    KeySym s = u == '\n' || u == '\r' ? 0xff0d : u == '\t' ? 0xff09 : u < 0x100 ? u : 0x01000000 | u;
    if (wl) { wl_type(s); return; }
    static int spare; static KeySym cur;
    if (!spare) {
        int lo, hi, per; XDisplayKeycodes(I, &lo, &hi);
        KeySym *m = XGetKeyboardMapping(I, lo, hi - lo + 1, &per);
        for (int c = hi; c >= lo && !spare; c--) { bool used = false; for (int j = 0; j < per; j++) used |= m[(c - lo) * per + j] != 0; if (!used) spare = c; }
        XFree(m);
        if (!spare) return;
    }
    if (s != cur) {
        KeySym two[2] = { s, s }; XChangeKeyboardMapping(I, spare, 2, two, 1); XSync(I, False);
        cur = s; usleep(15000); // programs reload the key map first
    }
    XTestFakeKeyEvent(I, spare, True, 0); XTestFakeKeyEvent(I, spare, False, 0); XSync(I, False);
    usleep(4000);
}

static void message(uint8_t type, const uint8_t *b, uint32_t n) {
    switch (type) {
    case 'a': if (n >= 4) flow_ack(g32(b)); break;
    case 'm': if (n >= 4) { move_to(g16(b), g16(b + 2)); } break;
    case 'b': if (n >= 2) { button(b[0], b[1]); flush(); } break;
    case 'w': if (n >= 4) {
        int dx = MAX(-20, MIN(20, (int16_t)g16(b))), dy = MAX(-20, MIN(20, (int16_t)g16(b + 2)));
        if (wl) { wl_wheel(dx, dy); break; }
        for (int i = 0; i < abs(dy); i++) { button(dy > 0 ? 4 : 5, true); button(dy > 0 ? 4 : 5, false); }
        for (int i = 0; i < abs(dx); i++) { button(dx > 0 ? 6 : 7, true); button(dx > 0 ? 6 : 7, false); }
        XFlush(I);
    } break;
    case 'k': if (n >= 3) { key(g16(b), b[2]); flush(); } break;
    case 'x': release_all(); break;
    case 'u': for (uint32_t i = 0; i + 4 <= n; i += 4) type_char(g32(b + i)); break;
    case 't': clip_set("UTF8_STRING", b, n); break;
    case 'i': clip_set("image/png", b, n); break;
    case 'q': send1('Q', b, n); break;
    case 'K': want_key = true; wake(); break;
    case 'r': if (n >= 4) { want_size = g32(b); wake(); } break;
    case 'c': mic_packet(b, n); break;
    case 'l': if (system("(loginctl lock-session $DESKLINK_SESSION; xflock4 || xdg-screensaver lock) >/dev/null 2>&1 &") < 0) {} break;
    case 'o': if (n >= 5) {
        int v = (int32_t)g32(b + 1);
        switch (b[0]) {
        case 1: quality = MAX(0, MIN(100, v)); break;
        case 2: max_fps = MAX(5, MIN(120, v)); break;
        case 3: max_kbps = MAX(500, MIN(200000, v)); break;
        case 4: want_audio = v; break;
        case 5: want_mon = MAX(-1, MIN(15, v)); if (wl) W.again = true; else remake = true; break;
        case 6: lossless = v; break;
        }
        wake();
    } break;
    }
}

static void *input_thread(void *u) {
    (void)u; uint8_t h[5];
    while (running && get(h, 5)) {
        uint32_t n = g32(h);
        if (n > MAXMSG) break;
        uint8_t *b = xmalloc(n);
        if (get(b, n)) message(h[4], b, n);
        free(b);
    }
    release_all();
    if (mic) mic_packet(NULL, 0);
    stop();
    return NULL;
}

// ---- main

static int probe(void) {
    alarm(4); // a hung X server must not hang the list
    if (wl) return wl_probe();
    Display *d = XOpenDisplay(dpy_name);
    if (!d) return 1;
    printf("\"width\":%d,\"height\":%d", DisplayWidth(d, DefaultScreen(d)), DisplayHeight(d, DefaultScreen(d)));
    return 0;
}

static int selftest(void) {
    uint8_t b[4]; p32(b, 0x80a1b2c3); assert(g32(b) == 0x80a1b2c3); p16(b, 65535); assert(g16(b) == 65535);
    if (pipe2(wake_fd, O_NONBLOCK)) return 1;
    // window opens again on acks, and shrinks when a queue builds up
    uint32_t s = flow_send(300000); assert(!flow_open(NULL)); flow_ack(s); assert(flow_open(NULL));
    double w = flow.window; flow.min_rtt = 0.001; s = flow_send(1000); flow.sent[(flow.head - 1) % 4096].at -= 0.5; flow_ack(s); assert(flow.window < w);
    // colours, odd sizes included
    S.w = 65; S.h = 3; S.pix = xmalloc(65 * 3 * 4);
    for (int i = 0; i < 65 * 3; i++) S.pix[i] = 0xffffff;
    S.yuv = av_frame_alloc(); S.yuv->format = AV_PIX_FMT_YUV420P; S.yuv->width = 66; S.yuv->height = 4; av_frame_get_buffer(S.yuv, 0);
    to_yuv(0, 0); to_yuv(1, 0);
    assert(S.yuv->data[0][65] == 235 && S.yuv->data[1][32] == 128 && S.yuv->data[2][32] == 128);
    for (int i = 0; i < 65 * 3; i++) S.pix[i] = 0xff0000;
    to_yuv(0, 0); assert(abs(S.yuv->data[0][0] - 63) <= 1 && abs(S.yuv->data[2][0] - 240) <= 1);
    puts("self-test passed"); return 0;
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--selftest")) return selftest();
    bool pr = argc == 3 && !strcmp(argv[1], "--probe");
    int rw = 0, rh = 0;
    bool rs = argc == 4 && !strcmp(argv[1], "--resize") && sscanf(argv[2], "%dx%d", &rw, &rh) == 2;
    if (!pr && !rs && argc != 2) { fprintf(stderr, "usage: desklink-stream [--probe | --resize WxH] :display\n"); return 2; }
    dpy_name = argv[argc - 1]; wl = !strcmp(dpy_name, "wayland");
    XInitThreads(); XSetErrorHandler(x_error);
    if (pr) return probe();
    if (rs) {
        if (!(S.d = XOpenDisplay(dpy_name))) return 1;
        S.root = DefaultRootWindow(S.d); resize(rw, rh);
        return 0;
    }
    if (!wl) setenv("DISPLAY", dpy_name, 1);
    signal(SIGPIPE, SIG_IGN);
    out_fd = fcntl(1, F_DUPFD_CLOEXEC, 10); dup2(2, 1); // nothing we start may write into the stream or hold it open
    if (out_fd < 0 || pipe2(wake_fd, O_NONBLOCK | O_CLOEXEC)) { perror("desklink"); return 1; }
    av_log_set_level(AV_LOG_QUIET);
    if (wl) { if (!wl_start()) return 1; S.w = W.w; S.h = W.h; }
    else {
    S.d = XOpenDisplay(dpy_name); I = XOpenDisplay(dpy_name);
    if (!S.d || !I) { fprintf(stderr, "desklink: cannot open display %s\n", dpy_name); return 1; }
    XSetIOErrorHandler(x_io_error);
    S.root = DefaultRootWindow(S.d);
    XTestGrabControl(I, True);
    XWindowAttributes a; XGetWindowAttributes(S.d, S.root, &a); S.w = a.width; S.h = a.height;
    }
    pthread_t t;
    pthread_create(&t, NULL, input_thread, NULL);
    pthread_t c; pthread_create(&c, NULL, clip_thread, NULL);
    pthread_t s; pthread_create(&s, NULL, audio_thread, NULL);
    stream();
    _exit(0);
}
