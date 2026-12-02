#ifndef PSI_HOST_GHOSTTY_VT_H
#define PSI_HOST_GHOSTTY_VT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

bool psi_ghostty_vt_available(void);
bool psi_ghostty_vt_paste_is_safe(const char *data, size_t len);
bool psi_ghostty_vt_sgr_analyze(
    const char *seq, size_t len, bool *resets, bool *sets_underline, bool *clears_underline);
const char *psi_ghostty_vt_osc_kind(const char *seq, size_t len);
char *psi_ghostty_vt_render_screen(
    const char *vt_bytes, size_t len, uint16_t cols, uint16_t rows, size_t *out_len);

#endif
