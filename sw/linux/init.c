// /init for the first BriansRISCV Linux boot: a freestanding rv64imac
// program using raw Linux syscalls (no libc, no floating point). It prints a
// banner and what the kernel reports, then runs a tiny shell on the console.
//
//   riscv64-unknown-elf-gcc -march=rv64imac -mabi=lp64 -O2 -static -nostdlib
//       -ffreestanding -fno-pic -mno-relax -o init init.c   (no gp: _start never sets it)
typedef unsigned long u64;
typedef long          s64;

static s64 sys(s64 n, s64 a, s64 b, s64 c) {
    register s64 a0 asm("a0") = a, a1 asm("a1") = b, a2 asm("a2") = c, a7 asm("a7") = n;
    asm volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a7) : "memory");
    return a0;
}
static s64 sys5(s64 n, s64 a, s64 b, s64 c, s64 d, s64 e) {
    register s64 a0 asm("a0") = a, a1 asm("a1") = b, a2 asm("a2") = c, a3 asm("a3") = d, a4 asm("a4") = e,
                 a7 asm("a7") = n;
    asm volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a3), "r"(a4), "r"(a7) : "memory");
    return a0;
}
enum { SYS_mount = 40, SYS_read = 63, SYS_write = 64, SYS_exit = 93, SYS_clock_gettime = 113,
       SYS_uname = 160, SYS_sysinfo = 179, SYS_openat = 56, SYS_close = 57 };

static u64 len(const char* s) { u64 n = 0; while (s[n]) ++n; return n; }
static void puts_(const char* s) { sys(SYS_write, 1, (s64)s, (s64)len(s)); }
static void putu(u64 v) {
    char b[24]; int i = 23; b[i] = 0;
    do { b[--i] = (char)('0' + v % 10); v /= 10; } while (v);
    puts_(b + i);
}
static int eq(const char* a, const char* b) { while (*a && *a == *b) { ++a; ++b; } return *a == *b; }
static int starts(const char* a, const char* p) { while (*p) if (*a++ != *p++) return 0; return 1; }

struct utsname { char sysname[65], nodename[65], release[65], version[65], machine[65], domain[65]; };
struct timespec { s64 sec, nsec; };
struct sysinfo_t { s64 uptime; u64 loads[3], totalram, freeram, sharedram, bufferram, totalswap, freeswap;
                   unsigned short procs, pad; u64 totalhigh, freehigh; unsigned mem_unit; char f[8]; };

static void cmd_uname(void) {
    static struct utsname u;
    sys(SYS_uname, (s64)&u, 0, 0);
    puts_(u.sysname); puts_(" "); puts_(u.release); puts_(" "); puts_(u.version);
    puts_(" "); puts_(u.machine); puts_("\n");
}
static void cmd_uptime(void) {
    struct timespec t;
    sys(SYS_clock_gettime, 1 /* CLOCK_MONOTONIC */, (s64)&t, 0);
    puts_("up "); putu((u64)t.sec); puts_(".");
    u64 ms = (u64)t.nsec / 1000000; if (ms < 100) puts_("0"); if (ms < 10) puts_("0"); putu(ms);
    puts_(" s (simulated)\n");
}
static void cmd_mem(void) {
    static struct sysinfo_t si;
    sys(SYS_sysinfo, (s64)&si, 0, 0);
    puts_("RAM "); putu(si.totalram * si.mem_unit >> 10); puts_(" KB total, ");
    putu(si.freeram * si.mem_unit >> 10); puts_(" KB free\n");
}
static void cmd_cat(const char* path) {
    static char buf[512];
    s64 fd = sys(SYS_openat, -100 /* AT_FDCWD */, (s64)path, 0);
    if (fd < 0) { puts_("cannot open "); puts_(path); puts_("\n"); return; }
    for (;;) {
        s64 n = sys(SYS_read, fd, (s64)buf, sizeof buf);
        if (n <= 0) break;
        sys(SYS_write, 1, (s64)buf, n);
    }
    sys(SYS_close, fd, 0, 0);
}

void _start(void) __attribute__((noreturn, section(".text.start")));
void _start(void) {
    sys5(SYS_mount, (s64)"proc", (s64)"/proc", (s64)"proc", 0, 0);
    puts_("\n*** BriansRISCV: Linux userspace is running ***\n\n");
    cmd_uname();
    cmd_mem();
    cmd_uptime();
    puts_("\ncommands: uname, uptime, mem, cpuinfo, echo <text>, help\n");
    static char line[128];
    for (;;) {
        puts_("brians# ");
        u64 n = 0;
        for (;;) {
            char ch;
            if (sys(SYS_read, 0, (s64)&ch, 1) != 1) continue;
            if (ch == '\r') ch = '\n';
            if (ch == '\n') { puts_("\n"); break; }
            if (n + 1 < sizeof line) line[n++] = ch;
        }
        line[n] = 0;
        if (eq(line, "uname")) cmd_uname();
        else if (eq(line, "uptime")) cmd_uptime();
        else if (eq(line, "mem")) cmd_mem();
        else if (eq(line, "cpuinfo")) cmd_cat("/proc/cpuinfo");
        else if (starts(line, "echo ")) { puts_(line + 5); puts_("\n"); }
        else if (eq(line, "help")) puts_("commands: uname, uptime, mem, cpuinfo, echo <text>, help\n");
        else if (n) { puts_(line); puts_(": not found\n"); }
    }
}
