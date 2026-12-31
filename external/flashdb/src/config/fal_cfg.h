/*
 * Default placeholder FAL configuration header used when FlashDB is built
 * without compiling the bundled FAL table sources (`include_fal_src = false`).
 *
 * Boards using the bundled FAL C implementation (`include_fal_src = true`)
 * inject their own `fal_cfg.h` defining `FAL_FLASH_DEV_TABLE` and
 * `FAL_PART_TABLE` via `addIncludePath(...)`.
 */
#ifndef _FAL_CFG_H_
#define _FAL_CFG_H_

#endif /* _FAL_CFG_H_ */
