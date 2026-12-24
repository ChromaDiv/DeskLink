// The main screen of a GNOME Wayland session (Ubuntu's default), included by desklink-stream.c.
// Mutter, GNOME's compositor, offers screen casting and input over D-Bus to programs of the logged-in user;
// the picture and the pointer's shape arrive through PipeWire.
#include <gio/gio.h>
#include <pipewire/pipewire.h>
#include <spa/param/video/format-utils.h>

#define RD "org.gnome.Mutter.RemoteDesktop"
#define SC "org.gnome.Mutter.ScreenCast"
#define DC "org.gnome.Mutter.DisplayConfig"

typedef struct { char conn[64]; int x, y, w, h, lw, lh; } Mon; // lw, lh: its size in the desktop's own units, which x and y use too

static struct {
    GDBusConnection *bus;
    char *rd, *stream;          // D-Bus paths of the remote desktop session and its picture
    struct pw_thread_loop *loop;
    struct pw_stream *pw;
    pthread_mutex_t lock;
    uint32_t *pix; int w, h;    // newest frame; under lock
    atomic_bool fresh, again;   // a frame arrived / the monitors changed
    atomic_uint node;
    struct spa_video_info_raw fmt;
} W = { .lock = PTHREAD_MUTEX_INITIALIZER };

static GVariant *wl_call(const char *name, const char *path, const char *iface, const char *method, GVariant *args) {
    GError *e = NULL;
    GVariant *r = g_dbus_connection_call_sync(W.bus, name, path, iface, method, args, NULL, G_DBUS_CALL_FLAGS_NONE, 8000, NULL, &e);
    if (!r) { fprintf(stderr, "desklink: %s: %s\n", method, e->message); g_error_free(e); }
    return r;
}
static void wl_input(const char *method, GVariant *args) { // no waiting for the answer; calls stay in order
    if (W.rd) g_dbus_connection_call(W.bus, RD, W.rd, RD ".Session", method, args, NULL, G_DBUS_CALL_FLAGS_NONE, -1, NULL, NULL, NULL);
}

static bool wl_bus(void) {
    if (!W.bus) W.bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    return W.bus != NULL;
}

static GVariant *wl_state(void) { return wl_call(DC, "/org/gnome/Mutter/DisplayConfig", DC, "GetCurrentState", NULL); }

// A monitor's modes, from GetCurrentState: (id, width, height, refresh, preferred scale, scales, properties)
static GVariant *wl_modes(GVariant *state, const char *conn) {
    GVariant *mons = g_variant_get_child_value(state, 1), *found = NULL;
    for (gsize i = 0; i < g_variant_n_children(mons) && !found; i++) {
        GVariant *m = g_variant_get_child_value(mons, i); const char *c;
        g_variant_get_child(m, 0, "(&s&s&s&s)", &c, NULL, NULL, NULL);
        if (!strcmp(c, conn)) found = g_variant_get_child_value(m, 1);
        g_variant_unref(m);
    }
    g_variant_unref(mons);
    return found;
}
static bool wl_current(GVariant *mode) {
    GVariant *p = g_variant_get_child_value(mode, 6); gboolean on = FALSE;
    g_variant_lookup(p, "is-current", "b", &on); g_variant_unref(p);
    return on;
}

static int wl_monitors(GVariant *state, Mon *out, int max) {
    guint32 layout = 1; // 1: monitors are laid out in scaled units, 2: in pixels
    GVariant *props = g_variant_get_child_value(state, 3); g_variant_lookup(props, "layout-mode", "u", &layout); g_variant_unref(props);
    GVariant *logical = g_variant_get_child_value(state, 2); int n = 0;
    for (gsize i = 0; i < g_variant_n_children(logical) && n < max; i++) {
        GVariant *l = g_variant_get_child_value(logical, i), *specs = g_variant_get_child_value(l, 5);
        if (g_variant_n_children(specs)) {
            Mon *m = &out[n++]; const char *c; memset(m, 0, sizeof *m);
            g_variant_get_child(l, 0, "i", &m->x); g_variant_get_child(l, 1, "i", &m->y);
            g_variant_get_child(specs, 0, "(&s&s&s&s)", &c, NULL, NULL, NULL); snprintf(m->conn, sizeof m->conn, "%s", c);
            GVariant *modes = wl_modes(state, m->conn);
            for (gsize j = 0; modes && j < g_variant_n_children(modes); j++) {
                GVariant *o = g_variant_get_child_value(modes, j);
                if (wl_current(o)) { g_variant_get_child(o, 1, "i", &m->w); g_variant_get_child(o, 2, "i", &m->h); }
                g_variant_unref(o);
            }
            if (modes) g_variant_unref(modes);
            double scale; guint32 tr; g_variant_get_child(l, 2, "d", &scale); g_variant_get_child(l, 3, "u", &tr);
            if (tr & 1) { int t = m->w; m->w = m->h; m->h = t; } // turned on its side
            if (layout != 1 || scale <= 0) scale = 1;
            m->lw = m->w / scale + 0.5; m->lh = m->h / scale + 0.5;
        }
        g_variant_unref(specs); g_variant_unref(l);
    }
    g_variant_unref(logical);
    return n;
}

static int wl_probe(void) {
    GVariant *s = wl_bus() ? wl_state() : NULL; Mon m[16];
    if (!s || !wl_monitors(s, m, 16)) return 1;
    printf("\"width\":%d,\"height\":%d", m[0].w, m[0].h);
    return 0;
}

static void wl_hello(void) {
    char b[8192]; int n = 0, lw = 0, lh = 0; Mon m[16];
    GVariant *s = wl_state(); int nm = s ? wl_monitors(s, m, 16) : 0, shown = MAX(want_mon, 0);
    n += snprintf(b, sizeof b, "{\"version\":%d,\"display\":\"wayland\",\"encoder\":\"%s\",\"monitors\":[", VERSION, S.enc->codec->name);
    for (int i = 0; i < nm; i++) n += snprintf(b + n, sizeof b - n, "%s[%d,%d,%d,%d]", i ? "," : "", m[i].x, m[i].y, m[i].w, m[i].h);
    n += snprintf(b + n, sizeof b - n, "],\"modes\":[");
    GVariant *modes = shown < nm ? wl_modes(s, m[shown].conn) : NULL; bool any = false;
    for (gsize j = 0; modes && j < g_variant_n_children(modes) && n < 7000; j++) {
        int w, h; GVariant *o = g_variant_get_child_value(modes, j);
        g_variant_get_child(o, 1, "i", &w); g_variant_get_child(o, 2, "i", &h); g_variant_unref(o);
        if (w == lw && h == lh) continue; // the same size at another refresh rate
        lw = w; lh = h;
        n += snprintf(b + n, sizeof b - n, "%s[%d,%d]", any ? "," : "", w, h); any = true;
    }
    if (modes) g_variant_unref(modes);
    if (s) g_variant_unref(s);
    n += snprintf(b + n, sizeof b - n, "],\"anySize\":false,\"monitor\":%d}", (int)want_mon);
    send1('H', b, n);
}

// Switches the shown monitor to another of its modes. "Temporary" to GNOME: the next login has the old one again.
static void wl_resize(int w, int h) {
    GVariant *s = wl_state(); Mon m[16]; int nm = s ? wl_monitors(s, m, 16) : 0, shown = MAX(want_mon, 0);
    if (shown >= nm) { if (s) g_variant_unref(s); return; }
    GVariant *logical = g_variant_get_child_value(s, 2); GVariantBuilder all; bool found = false;
    g_variant_builder_init(&all, G_VARIANT_TYPE("a(iiduba(ssa{sv}))"));
    for (int i = 0; i < nm; i++) {
        GVariant *l = g_variant_get_child_value(logical, i), *modes = wl_modes(s, m[i].conn);
        int x, y; double scale, best = 0, keep = 0; guint32 tr; gboolean prim; char id[128] = "";
        g_variant_get_child(l, 0, "i", &x); g_variant_get_child(l, 1, "i", &y); g_variant_get_child(l, 2, "d", &scale);
        g_variant_get_child(l, 3, "u", &tr); g_variant_get_child(l, 4, "b", &prim);
        for (gsize j = 0; modes && j < g_variant_n_children(modes); j++) {
            GVariant *o = g_variant_get_child_value(modes, j), *sc = g_variant_get_child_value(o, 5);
            const char *name; int mw, mh; double hz, pref;
            g_variant_get_child(o, 0, "&s", &name); g_variant_get_child(o, 1, "i", &mw); g_variant_get_child(o, 2, "i", &mh);
            g_variant_get_child(o, 3, "d", &hz); g_variant_get_child(o, 4, "d", &pref);
            if (i == shown ? mw == w && mh == h && hz > best : wl_current(o)) {
                best = hz; snprintf(id, sizeof id, "%s", name); keep = pref;
                for (gsize k = 0; k < g_variant_n_children(sc); k++) { double v; g_variant_get_child(sc, k, "d", &v); if (v > scale - 0.01 && v < scale + 0.01) keep = v; }
                found |= i == shown;
            }
            g_variant_unref(sc); g_variant_unref(o);
        }
        GVariantBuilder one; g_variant_builder_init(&one, G_VARIANT_TYPE("a(ssa{sv})"));
        g_variant_builder_add(&one, "(ssa{sv})", m[i].conn, id, NULL);
        g_variant_builder_add(&all, "(iiduba(ssa{sv}))", x, y, keep, tr, prim, &one);
        if (modes) g_variant_unref(modes);
        g_variant_unref(l);
    }
    if (found) {
        guint32 serial; g_variant_get_child(s, 0, "u", &serial);
        GVariant *r = wl_call(DC, "/org/gnome/Mutter/DisplayConfig", DC, "ApplyMonitorsConfig", g_variant_new("(uua(iiduba(ssa{sv}))a{sv})", serial, 1u, &all, NULL));
        if (r) g_variant_unref(r);
    } else g_variant_builder_clear(&all);
    g_variant_unref(logical); g_variant_unref(s);
}

// ---- picture (PipeWire's thread)

static void wl_param(void *u, uint32_t id, const struct spa_pod *p) {
    (void)u;
    if (!p || id != SPA_PARAM_Format || spa_format_video_raw_parse(p, &W.fmt) < 0) return;
    int w = W.fmt.size.width, h = W.fmt.size.height;
    if (w < 1 || h < 1 || w > 16384 || h > 16384) return;
    pthread_mutex_lock(&W.lock);
    if (w != W.w || h != W.h) { free(W.pix); W.pix = xmalloc((size_t)w * h * 4); W.w = w; W.h = h; remake = true; }
    pthread_mutex_unlock(&W.lock);
    uint8_t buf[1024]; struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof buf); const struct spa_pod *out[2];
    out[0] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
        SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(4, 2, 8),
        SPA_PARAM_BUFFERS_dataType, SPA_POD_CHOICE_FLAGS_Int(1 << SPA_DATA_MemFd | 1 << SPA_DATA_MemPtr));
    #define CURSOR(n) (int)(sizeof(struct spa_meta_cursor) + sizeof(struct spa_meta_bitmap) + (n) * (n) * 4)
    out[1] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
        SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Cursor), SPA_PARAM_META_size, SPA_POD_CHOICE_RANGE_Int(CURSOR(384), CURSOR(1), CURSOR(384)));
    pw_stream_update_params(W.pw, out, 2);
}

static void wl_cursor(struct spa_buffer *b) {
    struct spa_meta *meta = spa_buffer_find_meta(b, SPA_META_Cursor);
    if (!meta || meta->size < sizeof(struct spa_meta_cursor)) return;
    struct spa_meta_cursor *c = meta->data;
    if (!c->id || c->bitmap_offset < sizeof *c || c->bitmap_offset + sizeof(struct spa_meta_bitmap) > meta->size) return; // the shape hasn't changed
    struct spa_meta_bitmap *m = SPA_PTROFF(c, c->bitmap_offset, struct spa_meta_bitmap);
    uint32_t w = m->size.width, h = m->size.height;
    if (!w || !h || w > 256 || h > 256 || m->stride < (int)w * 4 || c->bitmap_offset + m->offset + (size_t)m->stride * h > meta->size) return;
    bool bgr = m->format == SPA_VIDEO_FORMAT_BGRA || m->format == SPA_VIDEO_FORMAT_BGRx;
    static uint8_t out[8 + 256 * 256 * 4];
    p16(out, w); p16(out + 2, h); p16(out + 4, MIN(MAX(c->hotspot.x, 0), (int)w - 1)); p16(out + 6, MIN(MAX(c->hotspot.y, 0), (int)h - 1));
    for (uint32_t y = 0; y < h; y++) {
        const uint8_t *s = SPA_PTROFF(m, m->offset + (size_t)y * m->stride, uint8_t); uint8_t *o = out + 8 + (size_t)y * w * 4;
        for (uint32_t x = 0; x < w; x++, s += 4, o += 4) { o[0] = s[bgr ? 2 : 0]; o[1] = s[1]; o[2] = s[bgr ? 0 : 2]; o[3] = s[3]; }
    }
    send1('C', out, 8 + (size_t)w * h * 4);
}

static void wl_process(void *u) {
    (void)u; struct pw_buffer *b;
    while ((b = pw_stream_dequeue_buffer(W.pw))) {
        struct spa_data *d = &b->buffer->datas[0];
        wl_cursor(b->buffer);
        pthread_mutex_lock(&W.lock);
        int st = d->chunk->stride;
        // Buffers that only move the pointer have no picture (size 0) or are marked corrupted.
        if (d->data && d->chunk->size && !(d->chunk->flags & SPA_CHUNK_FLAG_CORRUPTED) && st >= W.w * 4
            && d->chunk->offset + (size_t)st * (W.h - 1) + (size_t)W.w * 4 <= d->maxsize) {
            for (int y = 0; y < W.h; y++) memcpy(W.pix + (size_t)y * W.w, SPA_PTROFF(d->data, d->chunk->offset + (size_t)y * st, void), (size_t)W.w * 4);
            W.fresh = true;
        }
        pthread_mutex_unlock(&W.lock);
        pw_stream_queue_buffer(W.pw, b);
    }
    if (W.fresh) wake();
}

static const struct pw_stream_events wl_events = { PW_VERSION_STREAM_EVENTS, .param_changed = wl_param, .process = wl_process };

static void wl_signal(GDBusConnection *c, const char *from, const char *path, const char *iface, const char *sig, GVariant *args, void *u) {
    (void)c; (void)from; (void)iface; (void)u;
    if (!strcmp(sig, "PipeWireStreamAdded")) { guint32 n; g_variant_get(args, "(u)", &n); W.node = n; }
    else if (!strcmp(sig, "MonitorsChanged")) { W.again = true; wake(); }
    else if (!strcmp(sig, "Closed") && W.rd && !strcmp(path, W.rd)) {
        fprintf(stderr, "desklink: The screen was locked, or the user logged out.\n"); _exit(1);
    }
}
static void *wl_loop(void *u) { g_main_loop_run(u); return NULL; }

static int wl_version(void) { // of GNOME; 0 if unknown
    GVariant *r = wl_call("org.gnome.Shell", "/org/gnome/Shell", "org.freedesktop.DBus.Properties", "Get", g_variant_new("(ss)", "org.gnome.Shell", "ShellVersion")), *v;
    if (!r) return 0;
    g_variant_get(r, "(v)", &v);
    int n = g_variant_is_of_type(v, G_VARIANT_TYPE_STRING) ? atoi(g_variant_get_string(v, NULL)) : 0;
    g_variant_unref(v); g_variant_unref(r);
    return n;
}

static void send_arrow(void) {
    static uint8_t c[8 + 12 * 18 * 4]; p16(c, 12); p16(c + 2, 18); p16(c + 4, 0); p16(c + 6, 0);
    for (int y = 0; y < 17; y++) for (int x = 0; x <= y && x < 12; x++) { // white with a black edge
        if (y > 11 && (x < y / 2 - 2 || x > y / 2 + 1)) continue;
        uint8_t *o = c + 8 + (y * 12 + x) * 4; bool edge = !x || x == y || x == 11 || (y == 11 && (x < 4 || x > 7)) || y == 16 || (y > 11 && (x == y / 2 - 2 || x == y / 2 + 1));
        o[0] = o[1] = o[2] = edge ? 0 : 255; o[3] = 255;
    }
    send1('C', c, sizeof c);
}

static bool wl_open(void) {
    GVariant *s = wl_state(); Mon m[16]; int nm = s ? wl_monitors(s, m, 16) : 0;
    if (s) g_variant_unref(s);
    if (!nm) { fprintf(stderr, "desklink: no monitor is connected there. Start a virtual desktop instead.\n"); return false; }
    if (want_mon >= nm) want_mon = -1;
    GVariant *r = wl_call(RD, "/org/gnome/Mutter/RemoteDesktop", RD, "CreateSession", NULL);
    if (!r) return false;
    char *rd; g_variant_get(r, "(o)", &rd); g_variant_unref(r);
    r = wl_call(RD, rd, "org.freedesktop.DBus.Properties", "Get", g_variant_new("(ss)", RD ".Session", "SessionId"));
    if (!r) return false;
    GVariant *v; char *sid, *sc; g_variant_get(r, "(v)", &v); g_variant_get(v, "s", &sid); g_variant_unref(v); g_variant_unref(r);
    GVariantBuilder o; g_variant_builder_init(&o, G_VARIANT_TYPE("a{sv}"));
    g_variant_builder_add(&o, "{sv}", "remote-desktop-session-id", g_variant_new_string(sid)); g_free(sid);
    r = wl_call(SC, "/org/gnome/Mutter/ScreenCast", SC, "CreateSession", g_variant_new("(a{sv})", &o));
    if (!r) return false;
    g_variant_get(r, "(o)", &sc); g_variant_unref(r);
    g_variant_builder_init(&o, G_VARIANT_TYPE("a{sv}"));
    // Its shape comes apart from the picture (2). GNOME 46 crashes when it does that for an area, so there the Mac
    // shows a plain arrow (0). shortcut: 50 is the next version tested, lower it after testing 47 to 49.
    bool area = want_mon < 0 && nm > 1, plain = area && wl_version() < 50;
    g_variant_builder_add(&o, "{sv}", "cursor-mode", g_variant_new_uint32(plain ? 0 : 2));
    if (plain) send_arrow();
    if (area) { // all monitors: the area around them
        int x0 = 1 << 20, y0 = 1 << 20, x1 = -(1 << 20), y1 = -(1 << 20);
        for (int i = 0; i < nm; i++) { x0 = MIN(x0, m[i].x); y0 = MIN(y0, m[i].y); x1 = MAX(x1, m[i].x + m[i].lw); y1 = MAX(y1, m[i].y + m[i].lh); }
        r = wl_call(SC, sc, SC ".Session", "RecordArea", g_variant_new("(iiiia{sv})", x0, y0, x1 - x0, y1 - y0, &o));
    } else r = wl_call(SC, sc, SC ".Session", "RecordMonitor", g_variant_new("(sa{sv})", m[MAX(want_mon, 0)].conn, &o));
    g_free(sc);
    if (!r) return false;
    g_free(W.stream); g_variant_get(r, "(o)", &W.stream); g_variant_unref(r);
    W.node = 0;
    if (!(r = wl_call(RD, rd, RD ".Session", "Start", NULL))) return false;
    g_variant_unref(r); W.rd = rd;
    // A PC without a keyboard gets one with the first key, which programs would miss; so tap Shift.
    wl_input("NotifyKeyboardKeycode", g_variant_new("(ub)", 42u, TRUE)); wl_input("NotifyKeyboardKeycode", g_variant_new("(ub)", 42u, FALSE));
    for (int i = 0; i < 500 && !W.node; i++) usleep(10000);
    if (!W.node) { fprintf(stderr, "desklink: GNOME did not share the screen\n"); return false; }

    uint8_t buf[1024]; struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof buf);
    const struct spa_pod *fmt = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
        SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video), SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
        SPA_FORMAT_VIDEO_format, SPA_POD_CHOICE_ENUM_Id(3, SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRA),
        SPA_FORMAT_VIDEO_size, SPA_POD_CHOICE_RANGE_Rectangle(&SPA_RECTANGLE(1920, 1080), &SPA_RECTANGLE(1, 1), &SPA_RECTANGLE(16384, 16384)),
        SPA_FORMAT_VIDEO_framerate, SPA_POD_Fraction(&SPA_FRACTION(0, 1)),
        SPA_FORMAT_VIDEO_maxFramerate, SPA_POD_CHOICE_RANGE_Fraction(&SPA_FRACTION(120, 1), &SPA_FRACTION(1, 1), &SPA_FRACTION(120, 1)));
    pw_thread_loop_lock(W.loop);
    if (!W.pw) {
        W.pw = pw_stream_new_simple(pw_thread_loop_get_loop(W.loop), "DeskLink", pw_properties_new(PW_KEY_MEDIA_TYPE, "Video", PW_KEY_MEDIA_CATEGORY, "Capture", PW_KEY_MEDIA_ROLE, "Screen", NULL), &wl_events, NULL);
    } else pw_stream_disconnect(W.pw);
    int e = W.pw ? pw_stream_connect(W.pw, PW_DIRECTION_INPUT, W.node, PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS, &fmt, 1) : -1;
    pw_thread_loop_unlock(W.loop);
    if (e < 0) fprintf(stderr, "desklink: PipeWire: %s\n", strerror(-e));
    return e >= 0;
}

static void wl_close(void) {
    char *old = W.rd; W.rd = NULL; // so its Closed signal is expected
    if (old) { GVariant *r = wl_call(RD, old, RD ".Session", "Stop", NULL); if (r) g_variant_unref(r); g_free(old); }
}

static bool wl_start(void) {
    if (!wl_bus()) { fprintf(stderr, "desklink: nobody is logged in to the main screen\n"); return false; }
    pw_init(NULL, NULL);
    W.loop = pw_thread_loop_new("desklink", NULL);
    if (!W.loop || pw_thread_loop_start(W.loop) < 0) { fprintf(stderr, "desklink: PipeWire is not running\n"); return false; }
    g_dbus_connection_signal_subscribe(W.bus, SC, SC ".Stream", "PipeWireStreamAdded", NULL, NULL, 0, wl_signal, NULL, NULL);
    g_dbus_connection_signal_subscribe(W.bus, RD, RD ".Session", "Closed", NULL, NULL, 0, wl_signal, NULL, NULL);
    g_dbus_connection_signal_subscribe(W.bus, DC, DC, "MonitorsChanged", NULL, NULL, 0, wl_signal, NULL, NULL);
    pthread_t t; pthread_create(&t, NULL, wl_loop, g_main_loop_new(NULL, FALSE));
    // While someone watches, the screen shouldn't lock by itself: GNOME ends the connection when it does. Ends with this program.
    g_dbus_connection_call(W.bus, "org.gnome.SessionManager", "/org/gnome/SessionManager", "org.gnome.SessionManager", "Inhibit",
                           g_variant_new("(susu)", "DeskLink", 0u, "Someone is connected", 8u), NULL, G_DBUS_CALL_FLAGS_NONE, -1, NULL, NULL, NULL);
    if (!wl_open()) return false;
    for (int i = 0; i < 800 && !W.fresh; i++) usleep(10000);
    if (!W.fresh) { fprintf(stderr, "desklink: no picture came from GNOME\n"); return false; }
    remake = false;
    return true;
}

static void wl_key(unsigned code, bool on) { wl_input("NotifyKeyboardKeycode", g_variant_new("(ub)", code, on)); }
static void wl_motion(int x, int y) { if (W.stream) wl_input("NotifyPointerMotionAbsolute", g_variant_new("(sdd)", W.stream, (double)x, (double)y)); }
static void wl_button(unsigned b, bool on) {
    static const int code[10] = { 0, 0x110, 0x112, 0x111, 0, 0, 0, 0, 0x113, 0x114 };
    if (b < 10 && code[b]) wl_input("NotifyPointerButton", g_variant_new("(ib)", code[b], on));
}
static void wl_wheel(int dx, int dy) {
    if (dy) wl_input("NotifyPointerAxisDiscrete", g_variant_new("(ui)", 0u, -dy));
    if (dx) wl_input("NotifyPointerAxisDiscrete", g_variant_new("(ui)", 1u, -dx));
}
static void wl_type(uint32_t sym) {
    wl_input("NotifyKeyboardKeysym", g_variant_new("(ub)", sym, TRUE)); wl_input("NotifyKeyboardKeysym", g_variant_new("(ub)", sym, FALSE));
    usleep(4000);
}
