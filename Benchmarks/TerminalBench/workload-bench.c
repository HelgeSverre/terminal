// Measures primary-screen scrollback flood, 60 Hz incremental TUI load, and
// memory scaling / reclamation using ordered DSR barriers.
#include <errno.h>
#include <fcntl.h>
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

static double clock_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void restore(void) {
    if (raw_mode) {
        const char end[] = "\033[0m\033[?25h\033[?1049l";
        (void)write(STDOUT_FILENO, end, sizeof(end) - 1);
        tcsetattr(STDIN_FILENO, TCSANOW, &saved);
        raw_mode = false;
    }
}

static void stop(int signo) { (void)signo; interrupted = 1; }

static void fail(const char *what) {
    int err = errno;
    restore();
    fprintf(stderr, "workload-bench: %s: %s\n", what, strerror(err));
    exit(1);
}

static void emit(const void *data, size_t count) {
    const unsigned char *p = data;
    while (count && !interrupted) {
        ssize_t n = write(STDOUT_FILENO, p, count);
        if (n > 0) { p += n; count -= (size_t)n; }
        else if (n < 0 && errno == EINTR) continue;
        else fail("write PTY");
    }
    if (interrupted) { errno = EINTR; fail("interrupted"); }
}

static double barrier(void) {
    tcflush(STDIN_FILENO, TCIFLUSH);
    double started = clock_seconds();
    emit("\033[6n", 4);
    int state = 0;
    double deadline = started + 30.0;
    while (!interrupted && clock_seconds() < deadline) {
        struct pollfd fd = {.fd = STDIN_FILENO, .events = POLLIN};
        int result = poll(&fd, 1, 100);
        if (result < 0 && errno == EINTR) continue;
        if (result < 0 || (fd.revents & (POLLHUP | POLLERR))) fail("read DSR");
        if (!result) continue;
        unsigned char c;
        if (read(STDIN_FILENO, &c, 1) != 1) continue;
        if (c == 27) { state = 1; continue; }
        switch (state) {
        case 1: state = c == '[' ? 2 : 0; break;
        case 2: state = (c >= '0' && c <= '9') ? 3 : 0; break;
        case 3: if (c == ';') state = 4; else if (c < '0' || c > '9') state = 0; break;
        case 4: state = (c >= '0' && c <= '9') ? 5 : 0; break;
        case 5:
            if (c == 'R') return (clock_seconds() - started) * 1000.0;
            if (c < '0' || c > '9') state = 0;
            break;
        default: break;
        }
    }
    errno = interrupted ? EINTR : ETIMEDOUT;
    fail("ordered DSR drain");
    return 0;
}

static void append_marker(const char *path, const char *name) {
    if (!path) return;
    FILE *f = fopen(path, "a");
    if (!f) fail("open marker file");
    fprintf(f, "%s %.6f\n", name, clock_seconds());
    fclose(f);
}

static int compare_doubles(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static void sleep_ms(int ms) {
    struct timespec ts = {.tv_sec = ms / 1000, .tv_nsec = (long)(ms % 1000) * 1000000L};
    while (nanosleep(&ts, &ts) == -1 && errno == EINTR && !interrupted) {}
}

int main(int argc, char **argv) {
    const char *output = NULL;
    const char *markers = NULL;
    const char *terminal_name = "unknown";
    size_t flood_bytes = 32 * 1024 * 1024;
    int flood_runs = 5;
    int tui_seconds = 6;
    int memory_lines = 50000;

    static struct option options[] = {
        {"output", required_argument, NULL, 'o'},
        {"markers", required_argument, NULL, 'm'},
        {"terminal", required_argument, NULL, 't'},
        {"flood-bytes", required_argument, NULL, 'b'},
        {"flood-runs", required_argument, NULL, 'r'},
        {"tui-seconds", required_argument, NULL, 's'},
        {"memory-lines", required_argument, NULL, 'l'},
        {0, 0, 0, 0}
    };
    int ch;
    while ((ch = getopt_long(argc, argv, "o:m:t:b:r:s:l:", options, NULL)) != -1) {
        switch (ch) {
        case 'o': output = optarg; break;
        case 'm': markers = optarg; break;
        case 't': terminal_name = optarg; break;
        case 'b': flood_bytes = (size_t)strtoull(optarg, NULL, 10); break;
        case 'r': flood_runs = atoi(optarg); break;
        case 's': tui_seconds = atoi(optarg); break;
        case 'l': memory_lines = atoi(optarg); break;
        default: return 2;
        }
    }
    if (!output) {
        fprintf(stderr, "workload-bench: --output is required\n");
        return 2;
    }

    signal(SIGINT, stop);
    signal(SIGTERM, stop);
    if (tcgetattr(STDIN_FILENO, &saved) != 0) fail("tcgetattr");
    struct termios next = saved;
    next.c_lflag &= ~(unsigned long)(ICANON | ECHO);
    next.c_cc[VMIN] = 1;
    next.c_cc[VTIME] = 0;
    if (tcsetattr(STDIN_FILENO, TCSANOW, &next) != 0) fail("tcsetattr");
    raw_mode = true;

    // Wait briefly for window sizing to settle, then read geometry.
    sleep_ms(300);
    struct winsize ws = {0};
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) != 0) fail("TIOCGWINSZ");
    barrier();

    // 1. Memory at scale: idle -> 50k lines -> clear scrollback (\033[3J)
    sleep_ms(1200);
    append_marker(markers, "memory_idle");
    sleep_ms(400);

    char grid[40];
    snprintf(grid, sizeof(grid), "grid_%u", ws.ws_col * 10000U + ws.ws_row);
    append_marker(markers, grid);
    const char *mem_pattern = memory_lines == 4000 ? "Line 000000 sentinel\r\n" : "Line 000000 \033[38;2;84;210;160mscrollback\033[0m 猫 é 👩🏽‍💻 🇳🇴 ∑─▁▂▃▄▅▆▇█\n";
    size_t mem_pat_len = strlen(mem_pattern);
    size_t chunk_lines = 256;
    char *mem_chunk = malloc(mem_pat_len * chunk_lines);
    if (!mem_chunk) fail("malloc mem_chunk");
    int remaining = memory_lines;
    while (remaining > 0) {
        size_t batch = (size_t)remaining < chunk_lines ? (size_t)remaining : chunk_lines;
        for (size_t i = 0; i < batch; i++) {
            char *line = mem_chunk + i * mem_pat_len;
            memcpy(line, mem_pattern, mem_pat_len);
            char prefix[32];
            snprintf(prefix, sizeof(prefix), "Line %06d", memory_lines - remaining + (int)i);
            memcpy(line, prefix, 11);
            line[11] = ' ';
        }
        emit(mem_chunk, batch * mem_pat_len);
        remaining -= (int)batch;
    }
    free(mem_chunk);
    barrier();
    sleep_ms(1200);
    append_marker(markers, "memory_filled");
    sleep_ms(400);

    emit("\033[3J\033[2J\033[H", 11);
    barrier();
    sleep_ms(1500);
    append_marker(markers, "memory_cleared");
    sleep_ms(400);

    // 2. Primary-screen scrollback flood (no alternate screen, exercises history retention & eviction)
    const char *flood_pattern = "0123456789 \033[38;2;84;210;160mcolored\033[0m \033[48;2;18;35;70mbg\033[0m 猫 é 👩🏽‍💻 🇳🇴 ∑─▁▂▃▄\n";
    size_t flood_pat_len = strlen(flood_pattern);
    size_t buf_size = 65536 - (65536 % flood_pat_len);
    char *flood_buf = malloc(buf_size);
    if (!flood_buf) fail("malloc flood_buf");
    for (size_t off = 0; off < buf_size; off += flood_pat_len) {
        memcpy(flood_buf + off, flood_pattern, flood_pat_len);
    }

    double *flood_rates = calloc((size_t)flood_runs, sizeof(double));
    if (!flood_rates) fail("calloc flood_rates");
    append_marker(markers, "flood_start");
    for (int run = 0; run < flood_runs; run++) {
        double t0 = clock_seconds();
        size_t left = flood_bytes;
        while (left > 0) {
            size_t n = left < buf_size ? left : buf_size;
            emit(flood_buf, n);
            left -= n;
        }
        barrier();
        double dt = clock_seconds() - t0;
        flood_rates[run] = ((double)flood_bytes / (1024.0 * 1024.0)) / dt;
    }
    append_marker(markers, "flood_end");
    free(flood_buf);
    qsort(flood_rates, (size_t)flood_runs, sizeof(double), compare_doubles);
    double flood_p50 = flood_rates[(flood_runs - 1) / 2];

    // 3. 60 Hz incremental TUI load on alternate screen (4 changing rows on full grid)
    emit("\033[?1049h\033[?25l\033[2J\033[H", 18);
    int rows = ws.ws_row > 0 ? ws.ws_row : 40;
    int cols = ws.ws_col > 0 ? ws.ws_col : 120;
    char line[512];
    for (int r = 1; r <= rows; r++) {
        int len = snprintf(line, sizeof(line),
            "\033[%d;1H\033[38;2;180;190;210mRow %02d │ static pane content with syntax \033[38;2;120;210;140mhighlighting\033[0m and Unicode ∑─▁▂▃▄",
            r, r);
        if (len > 0) emit(line, (size_t)len);
    }
    barrier();
    sleep_ms(400);

    int frames = tui_seconds * 60;
    double tui_t0 = clock_seconds();
    append_marker(markers, "tui_start");
    static const char *spinners[] = {"⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"};
    for (int f = 0; f < frames && !interrupted; f++) {
        double target = tui_t0 + (double)(f + 1) / 60.0;
        char frame_buf[1024];
        int len = snprintf(frame_buf, sizeof(frame_buf),
            "\033[1;1H\033[48;2;24;36;56m\033[38;2;230;240;255m %s STATUS frame=%04d │ cpu=active │ cols=%d rows=%d \033[K\033[0m"
            "\033[%d;1H\033[38;2;120;220;160m[%04d] streaming log line with truecolor & emoji 👩🏽‍💻 tick=%d\033[K"
            "\033[%d;1H\033[38;2;220;180;100m[%04d] incremental diff update row B progress=%03d%%\033[K"
            "\033[%d;1H\033[38;2;150;170;220m> input prompt cursor_%d\033[K",
            spinners[f % 10], f, cols, rows,
            rows > 3 ? rows - 2 : 1, f, f * 17,
            rows > 2 ? rows - 1 : 1, f, (f * 100) / (frames > 0 ? frames : 1),
            rows, f % 2);
        if (len > 0) emit(frame_buf, (size_t)len);
        double now = clock_seconds();
        if (target > now) {
            double rem = target - now;
            struct timespec ts = {
                .tv_sec = (time_t)rem,
                .tv_nsec = (long)((rem - (double)(time_t)rem) * 1e9)
            };
            nanosleep(&ts, NULL);
        }
    }
    barrier();
    double tui_elapsed = clock_seconds() - tui_t0;
    append_marker(markers, "tui_end");
    sleep_ms(120);

    FILE *out = fopen(output, "w");
    if (!out) fail("open output");
    fprintf(out,
        "{\n"
        "  \"terminal\": \"%s\",\n"
        "  \"columns\": %d,\n"
        "  \"rows\": %d,\n"
        "  \"scrollback_flood_bytes\": %zu,\n"
        "  \"scrollback_flood_runs\": %d,\n"
        "  \"scrollback_flood_p50_mib_per_s\": %.4f,\n"
        "  \"tui_frames\": %d,\n"
        "  \"tui_elapsed_seconds\": %.4f,\n"
        "  \"memory_lines\": %d\n"
        "}\n",
        terminal_name, cols, rows, flood_bytes, flood_runs, flood_p50,
        frames, tui_elapsed, memory_lines);
    fclose(out);
    free(flood_rates);
    restore();
    return 0;
}
