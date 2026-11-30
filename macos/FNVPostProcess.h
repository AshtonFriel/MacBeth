#pragma once
#include <stdint.h>

// Optional C present hook registered with mtld3d_set_present_hook.
// Phase 0 (pre-commit):
//   0 -> declined (no post-processing active; fall back to mtld3d native present)
//   1 -> encoded into cmd_buf + presented drawable (unpaced)
//   2 -> encoded into cmd_buf + presented drawable (paced)
//   3 -> encoded LSFG interpolated frame into cmd_buf + presented drawable;
//        mtld3d will invoke phase 1 after committing cmd_buf to present the real frame.
// Phase 1 (post-commit, outside PresentState lock):
//   acquires second drawable from layer, encodes real frame into a fresh command buffer,
//   and commits it.
int fnv_mtld3d_present_hook(
    uint32_t phase,
    void *device,
    void *queue,
    void *cmd_buf,
    void *layer,
    void *drawable,
    void *source_tex,
    uint64_t seq,
    void *userdata);
