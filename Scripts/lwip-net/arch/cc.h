#ifndef LWIP_ARCH_CC_H
#define LWIP_ARCH_CC_H

#include <errno.h>
#include <inttypes.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define LWIP_TIMEVAL_PRIVATE 0
#include <sys/time.h>

#ifndef BYTE_ORDER
#define BYTE_ORDER LITTLE_ENDIAN
#endif

#define LWIP_PLATFORM_DIAG(x)   do {} while (0)
#define LWIP_PLATFORM_ASSERT(x) do {} while (0)
#define LWIP_RAND()             ((u32_t)arc4random())

/* Emit explicit MEM_ALIGNMENT instead of unaligned tentative arrays so Darwin
 * ld -r on arm64 does not inflate common-symbol alignment to 0x8000 (> 0x4000). */
#define LWIP_DECLARE_MEMORY_ALIGNED(variable_name, size) \
    u8_t variable_name[LWIP_MEM_ALIGN_BUFFER(size)] __attribute__((aligned(MEM_ALIGNMENT)))

#endif /* LWIP_ARCH_CC_H */
