#include <stdint.h>

/* Platform hooks for the BriansRISCV quad-core SoC (UART, CLINT timer, reset).
 * Standalone: this is not yet linked into OpenSBI, which also needs S-mode. */
#define BRIANS_RISCV_HART_COUNT     4
#define BRIANS_RISCV_STACK_SIZE     8192
#define BRIANS_RISCV_UART_ADDR      0x10000000UL
#define BRIANS_RISCV_CLINT_ADDR     0x02000000UL
#define BRIANS_RISCV_PLIC_ADDR      0x0C000000UL
#define BRIANS_RISCV_PLIC_NUM_SRCS  64
#define BRIANS_RISCV_TIMER_FREQ     100000000UL

static volatile uint8_t* const uart_base = (volatile uint8_t*)BRIANS_RISCV_UART_ADDR;

static void brians_uart_putc(char ch) {
    while ((uart_base[5] & 0x20U) == 0) {
        /* Wait for TX holding register empty */
    }
    uart_base[0] = (uint8_t)ch;
}

static int brians_early_init(int cold_boot) {
    if (cold_boot) {
        /* 8N1 line control. The core is machine-mode only (no MMU), so there
           is no TLB to flush; SFENCE.VMA would raise an illegal-instruction trap. */
        uart_base[3] = 0x03;
    }
    return 0;
}

static uint64_t brians_timer_value(void) {
    volatile uint64_t* mtime = (volatile uint64_t*)(BRIANS_RISCV_CLINT_ADDR + 0xBFF8UL);
    return *mtime;
}

static void brians_timer_event_start(uint64_t next_event) {
    uint64_t hartid;
    asm volatile("csrr %0, mhartid" : "=r"(hartid));
    volatile uint64_t* mtimecmp =
        (volatile uint64_t*)(BRIANS_RISCV_CLINT_ADDR + 0x4000UL + (hartid * 8UL));
    *mtimecmp = next_event;
}

static void brians_system_reset(uint32_t reset_type, uint32_t reset_reason) {
    (void)reset_type;
    (void)reset_reason;
    while (1) {
        asm volatile("wfi");
    }
}

struct brians_platform_ops {
    uint32_t hart_count;
    uint32_t stack_size;
    int (*early_init)(int cold_boot);
    void (*putc)(char ch);
    uint64_t (*timer_value)(void);
    void (*timer_start)(uint64_t next_event);
    void (*system_reset)(uint32_t type, uint32_t reason);
};

const struct brians_platform_ops platform = {
    .hart_count   = BRIANS_RISCV_HART_COUNT,
    .stack_size   = BRIANS_RISCV_STACK_SIZE,
    .early_init   = brians_early_init,
    .putc         = brians_uart_putc,
    .timer_value  = brians_timer_value,
    .timer_start  = brians_timer_event_start,
    .system_reset = brians_system_reset,
};
