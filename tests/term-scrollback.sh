#!/bin/sh
# tests/term-scrollback.sh - Verify ioniqtermd.c scrollback ring buffer (HIST_MAX=300),
# viewport compositing, sticky scroll on new output, alt-screen isolation,
# POST /api/term/scroll, and snap-to-bottom on clear/input.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
command -v "${CC:-cc}" >/dev/null 2>&1 || { echo "term-scrollback: skipped (no cc)"; exit 0; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# macOS exposes forkpty() in <util.h> instead of Linux <pty.h>
if [ "$(uname)" != "Linux" ]; then
    cat > "$TMP/pty.h" <<'EOF'
#include <util.h>
EOF
fi

cat > "$TMP/t.c" <<EOF
#define main real_main
#include "$ROOT/backend/ioniqtermd.c"
#undef main

static int bad = 0;

static void check(int cond, const char *what) {
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", what);
        bad = 1;
    }
}

static void feed(Term *t, const char *s) {
    term_feed(t, (const unsigned char *)s, strlen(s));
}

static void http_call(const char *req, char *out, size_t cap) {
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) { bad = 1; return; }
    (void)write(sv[0], req, strlen(req));
    shutdown(sv[0], SHUT_WR);
    handle_http(sv[1]);
    finish_client_socket(sv[1]);
    size_t off = 0;
    while (off + 1 < cap) {
        ssize_t n = read(sv[0], out + off, cap - 1 - off);
        if (n <= 0) break;
        off += (size_t)n;
    }
    out[off] = '\0';
    close(sv[0]);
}

static int row_is(int r, char c) {
    return g_term.main_buf[r][0].ch == (uint32_t)c;
}

int main(void) {
    char b[64];
    g_child_alive = 1;
    g_pty_fd = -1;
    term_init(&g_term, 80, 10);

    /* Feed 350 lines into a 10-row screen: 341 scroll-ups -> hist_len caps at HIST_MAX (300) */
    for (int i = 1; i <= 350; i++) {
        snprintf(b, sizeof(b), "line%03d\r\n", i);
        feed(&g_term, b);
    }
    check(g_term.hist_len == HIST_MAX, "hist_len capped at HIST_MAX (300)");
    check(g_term.view_off == 0, "initial view_off is 0");

    /* Live bottom shows line342..line350 and cursor highlight */
    SB sb;
    sb_init(&sb, 16384);
    render_screen_json(&g_term, &sb);
    check(strstr(sb.data, "\"scroll_off\":0,\"scroll_max\":300") != NULL, "live bottom scroll_off=0 scroll_max=300");
    check(strstr(sb.data, "line350") != NULL, "live bottom contains line350");
    check(strstr(sb.data, "background-color:#00a4e4;") != NULL, "live bottom shows cursor highlight");
    free(sb.data);

    /* Scroll up 20 rows via POST /api/term/scroll */
    char resp[32768];
    http_call("POST /api/term/scroll HTTP/1.0\r\nContent-Length: 8\r\n\r\ndelta=20", resp, sizeof(resp));
    check(strstr(resp, "\"ok\":true") != NULL && strstr(resp, "\"scroll_off\":20,\"scroll_max\":300") != NULL,
          "POST /api/term/scroll delta=20");

    sb_init(&sb, 16384);
    render_screen_json(&g_term, &sb);
    check(strstr(sb.data, "\"scroll_off\":20,\"scroll_max\":300") != NULL, "scrolled render reports scroll_off=20");
    check(strstr(sb.data, "line330") != NULL, "scrolled up 20 contains line330");
    check(strstr(sb.data, "line350") == NULL, "scrolled up 20 hides line350");
    check(strstr(sb.data, "background-color:#00a4e4;") == NULL, "cursor highlight suppressed while scrolled up");
    free(sb.data);

    /* New output while scrolled up pins the viewed lines by advancing view_off */
    feed(&g_term, "line351\r\nline352\r\n");
    check(g_term.view_off == 22, "new output advances view_off from 20 to 22");
    sb_init(&sb, 16384);
    render_screen_json(&g_term, &sb);
    check(strstr(sb.data, "line330") != NULL, "line330 remains pinned after new output");
    free(sb.data);

    /* Scroll to top clamps cleanly to HIST_MAX and shows oldest retained row */
    http_call("POST /api/term/scroll HTTP/1.0\r\nContent-Length: 10\r\n\r\ndelta=9999", resp, sizeof(resp));
    check(strstr(resp, "\"scroll_off\":300,\"scroll_max\":300") != NULL, "scroll clamps to HIST_MAX");
    sb_init(&sb, 16384);
    render_screen_json(&g_term, &sb);
    /* 352 newlines -> 343 scrolled off -> oldest in 300-row ring is line044 */
    check(strstr(sb.data, "line044") != NULL, "oldest retained history line044 visible at top");
    free(sb.data);

    /* Scroll down partially */
    http_call("POST /api/term/scroll HTTP/1.0\r\nContent-Length: 9\r\n\r\ndelta=-10", resp, sizeof(resp));
    check(strstr(resp, "\"scroll_off\":290,\"scroll_max\":300") != NULL, "delta=-10 moves down to 290");

    /* Alt-screen isolates scrollback */
    feed(&g_term, "\x1b[?1049hALT_SCREEN\r\n");
    sb_init(&sb, 16384);
    render_screen_json(&g_term, &sb);
    check(strstr(sb.data, "\"alt\":true,\"scroll_off\":0,\"scroll_max\":0") != NULL, "alt screen reports scroll 0/0");
    check(strstr(sb.data, "ALT_SCREEN") != NULL, "alt screen renders alt content");
    free(sb.data);
    feed(&g_term, "\x1b[?1049l");
    check(g_term.hist_len == HIST_MAX, "leaving alt screen preserves history");

    /* Reset scroll via POST /api/term/scroll reset=1 */
    http_call("POST /api/term/scroll HTTP/1.0\r\nContent-Length: 7\r\n\r\nreset=1", resp, sizeof(resp));
    check(strstr(resp, "\"scroll_off\":0,\"scroll_max\":300") != NULL, "reset=1 snaps to 0");

    /* clear_screen resets view_off to 0 */
    g_term.view_off = 15;
    feed(&g_term, "\x1b[2J");
    check(g_term.view_off == 0, "clear_screen resets view_off to 0");

    /* GET /api/term/screen?since=seq returns unchanged with scroll fields */
    snprintf(b, sizeof(b), "GET /api/term/screen?since=%lu HTTP/1.0\r\n\r\n", g_term.seq);
    http_call(b, resp, sizeof(resp));
    check(strstr(resp, "\"changed\":false") != NULL && strstr(resp, "\"scroll_off\":0,\"scroll_max\":300") != NULL,
          "unchanged screen includes scroll_off/scroll_max");

    /* Insert and delete lines (vim, less): also on the last row, only inside the scroll region, not into the scrollback */
    term_init(&g_term, 40, 5);
    feed(&g_term, "a\r\nb\r\nc\r\nd\r\ne\x1b[5;1H\x1b[M");
    check(row_is(3, 'd') && row_is(4, ' '), "DL on the last row clears it");
    term_init(&g_term, 40, 5);
    feed(&g_term, "a\r\nb\r\nc\r\nd\r\ne\x1b[5;1H\x1b[L");
    check(row_is(3, 'd') && row_is(4, ' '), "IL on the last row clears it");
    term_init(&g_term, 40, 5);
    feed(&g_term, "a\r\nb\r\nc\r\nd\r\ne\x1b[2;4r\x1b[1;1H\x1b[M\x1b[L\x1b[5;1H\x1b[M\x1b[L");
    check(row_is(0, 'a') && row_is(1, 'b') && row_is(3, 'd') && row_is(4, 'e'), "IL and DL outside the scroll region do nothing");
    term_init(&g_term, 40, 5);
    feed(&g_term, "a\r\nb\r\nc\x1b[1;1H\x1b[M");
    check(row_is(0, 'b') && g_term.hist_len == 0, "a deleted line does not go to the scrollback");

    /* The end of the shell is announced, once and after its last output */
    spawn_shell();
    check(g_child_alive && g_pty_fd >= 0, "shell started");
    (void)write_pty_bounded(g_pty_fd, "echo last-$((40+2)); exit\n", 26, 200);
    for (int i = 0; i < 100 && g_child_alive; i++) {
        struct timespec ts = { 0, 50000000 };
        nanosleep(&ts, NULL);
        drain_pty();
    }
    drain_pty();
    check(!g_child_alive, "shell ended");
    sb_init(&sb, 16384);
    render_screen_json(&g_term, &sb);
    const char *out = strstr(sb.data, "last-42"), *msg = strstr(sb.data, "[shell&nbsp;exited");
    check(out && msg && out < msg, "message about the end of the shell after its last output");
    check(msg && !strstr(msg + 1, "[shell&nbsp;exited"), "the message is there once");
    free(sb.data);

    return bad;
}
EOF

"${CC:-cc}" -I"$TMP" -O2 -Wall -Wextra -Wno-unused-function -o "$TMP/t" "$TMP/t.c"
"$TMP/t"
echo "term-scrollback.sh: ALL PASS"
