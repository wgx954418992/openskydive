#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <CoreGraphics/CoreGraphics.h>

uint32_t myb_search_hotkey(void);
void myb_draw_pointer(CGContextRef context);

typedef struct { double x, y; bool down, visible; } OSDPointer;
OSDPointer osd_pointer(const void *control);

void *osd_open(int32_t pid, uint32_t window, int32_t speed);
int32_t osd_status(const void *control);
int32_t osd_execute(const void *control, const uint8_t *data, size_t len);
void osd_cancel(const void *control);
void osd_destroy(void *control);
