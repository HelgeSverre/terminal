// Helper PTY program for cross-app interactive benchmarks:
// - key_to_photon: flips a high-contrast magenta block on every keystroke
// - scroll_smooth: pre-fills 50k colored/Unicode lines and waits for 'q'
// - resize_reflow: pre-fills 50k long wrapped lines, answers SIGWINCH with a DSR barrier
#include <errno.h>
#include <getopt.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static struct termios saved;
static bool raw_mode;
static volatile sig_atomic_t interrupted;
static volatile sig_atomic_t got_winch;

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_UPTIME_RAW, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static void restore(void) {
    if (raw_mode) {
        const char end[] = "\033[0m\033[?25h";
        (void)write(STDOUT_FILENO, end, sizeof(end) - 1);
        tcsetattr(STDIN_FILENO, TCSANOW, &saved);
        raw_mode = false;
    }
}

static void on_stop(int signo) { (void)signo; interrupted = 1; }
static void on_winch(int signo) { (void)signo; got_winch = 1; }

static void emit(const void *data, size_t count) {
    const unsigned char *p = data;
    while (count && !interrupted) {
        ssize_t n = write(STDOUT_FILENO, p, count);
        if (n > 0) { p += n; count -= (size_t)n; }
        else if (n < 0 && errno == EINTR) continue;
        else break;
    }
}

static void barrier(void) {
    tcflush(STDIN_FILENO, TCIFLUSH);
    emit("\033[6n", 4);
    int state = 0;
    uint64_t now = now_ns();
    uint64_t next_retry = now + 250000000ULL;
    uint64_t deadline = now + 15000000000ULL;
    while (!interrupted && (now = now_ns()) < deadline) {
        struct pollfd fd = {.fd = STDIN_FILENO, .events = POLLIN};
        int res = poll(&fd, 1, 50);
        if (res <= 0) {
            if (state == 0 && now_ns() >= next_retry) {
                emit("\033[6n", 4);
                next_retry = now_ns() + 250000000ULL;
            }
            continue;
        }
        unsigned char c;
        if (read(STDIN_FILENO, &c, 1) != 1) continue;
        if (c == 27) { state = 1; continue; }
        switch (state) {
        case 1: state = c == '[' ? 2 : 0; break;
        case 2: state = (c >= '0' && c <= '9') ? 3 : 0; break;
        case 3: if (c == ';') state = 4; else if (c < '0' || c > '9') state = 0; break;
        case 4: state = (c >= '0' && c <= '9') ? 5 : 0; break;
        case 5: if (c == 'R') return; if (c < '0' || c > '9') state = 0; break;
        default: break;
        }
    }
}

static void mark(const char *path, const char *label, uint64_t ts) {
    if (!path) return;
    FILE *f = fopen(path, "a");
    if (!f) return;
    fprintf(f, "%s %llu\n", label, (unsigned long long)ts);
    fclose(f);
}

static void fill_lines(int count, bool long_wrapped) {
    char buf[65536];
    size_t used = 0;
    for (int i = 0; i < count && !interrupted; i++) {
        char line[320];
        int len;
        if (count == 4000) {
            len = snprintf(line, sizeof(line), "Line %06d sentinel\r\n", i);
        } else if (long_wrapped) {
            len = snprintf(line, sizeof(line),
                "Line %06d \033[38;2;84;210;160mreflow-test\033[0m "
                "abcdefghijklmnopqrstuvwxyz0123456789 ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 "
                "猫 é 👩🏽‍💻 🇳🇴 ∑─▁▂▃▄▅▆▇█ abcdefghijklmnopqrstuvwxyz0123456789 end\n", i);
        } else {
            len = snprintf(line, sizeof(line),
                "Line %06d \033[38;2;%d;%d;180mscroll-smooth\033[0m 猫 é 👩🏽‍💻 🇳🇴 ∑─▁▂▃▄▅▆▇█\n",
                i, (i * 7) % 200 + 40, (i * 13) % 200 + 40);
        }
        if (len <= 0) continue;
        if (used + (size_t)len > sizeof(buf)) {
            emit(buf, used);
            used = 0;
        }
        memcpy(buf + used, line, (size_t)len);
        used += (size_t)len;
    }
    if (used > 0) emit(buf, used);
}

int main(int argc, char **argv) {
    const char *mode = NULL;
    const char *markers = NULL;
    int lines = 50000;

    static struct option options[] = {
        {"mode", required_argument, NULL, 'm'},
        {"markers", required_argument, NULL, 'o'},
        {"lines", required_argument, NULL, 'l'},
        {0, 0, 0, 0}
    };
    int ch;
    while ((ch = getopt_long(argc, argv, "m:o:l:", options, NULL)) != -1) {
        switch (ch) {
        case 'm': mode = optarg; break;
        case 'o': markers = optarg; break;
        case 'l': lines = atoi(optarg); break;
        default: return 2;
        }
    }
    if (!mode || !markers) return 2;

    signal(SIGINT, on_stop);
    signal(SIGTERM, on_stop);
    signal(SIGWINCH, on_winch);
    if (tcgetattr(STDIN_FILENO, &saved) != 0) return 1;
    struct termios next = saved;
    next.c_lflag &= ~(unsigned long)(ICANON | ECHO);
    next.c_cc[VMIN] = 1;
    next.c_cc[VTIME] = 0;
    if (tcsetattr(STDIN_FILENO, TCSANOW, &next) != 0) return 1;
    raw_mode = true;

    struct winsize grid = {0};
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &grid) == 0) {
        mark(markers, "grid", (uint64_t)grid.ws_col * 10000 + grid.ws_row);
    }
    if (strcmp(mode, "key_to_photon") == 0) {
        emit("\033[?25l\033[2J\033[H", 13);
        barrier();
        mark(markers, "ready", now_ns());
        // 8 rows x 60 cols of pure magenta (255, 0, 255)
        char magenta[1024];
        int mlen = 0;
        mlen += snprintf(magenta + mlen, sizeof(magenta) - (size_t)mlen, "\033[H");
        for (int r = 0; r < 8; r++) {
            mlen += snprintf(magenta + mlen, sizeof(magenta) - (size_t)mlen,
                "\033[48;2;255;0;255m%60s\033[0m\r\n", "");
        }
        bool shown = false;
        while (!interrupted) {
            unsigned char c = 0;
            ssize_t n = read(STDIN_FILENO, &c, 1);
            if (n <= 0) {
                if (n < 0 && errno == EINTR) continue;
                break;
            }
            if (c == 'q') break;
            shown = !shown;
            if (shown) emit(magenta, (size_t)mlen);
            else emit("\033[0m\033[2J\033[H", 11);
            mark(markers, shown ? "on" : "off", now_ns());
        }
    } else if (strcmp(mode, "scroll_smooth") == 0) {
        fill_lines(lines, false);
        barrier();
        mark(markers, "ready", now_ns());
        while (!interrupted) {
            struct pollfd fd = {.fd = STDIN_FILENO, .events = POLLIN};
            if (poll(&fd, 1, 100) > 0) {
                unsigned char c = 0;
                if (read(STDIN_FILENO, &c, 1) == 1 && c == 'q') break;
            }
        }
    } else if (strcmp(mode, "resize_reflow") == 0) {
        fill_lines(lines, lines != 4000);
        barrier();
        got_winch = 0;
        mark(markers, "ready", now_ns());
        while (!interrupted) {
            if (got_winch) {
                got_winch = 0;
                barrier();
                mark(markers, "reflow", now_ns());
            }
            struct pollfd fd = {.fd = STDIN_FILENO, .events = POLLIN};
            if (poll(&fd, 1, 20) > 0) {
                unsigned char c = 0;
                if (read(STDIN_FILENO, &c, 1) == 1 && c == 'q') break;
            }
        }
    }

    restore();
    return 0;
}
