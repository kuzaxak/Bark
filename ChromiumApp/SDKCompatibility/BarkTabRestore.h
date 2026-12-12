// Licensed under GPL-3.0. See LICENSE.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <BarcChromium/barc_bridge_api.h>

static inline int32_t BarkTabLastRestoreID(const struct BarcBridge *api,
                                           int32_t window) {
#ifdef BARC_HAS_TAB_RESTORE
  if (api->size >= offsetof(struct BarcBridge, tab_last_restore_id) +
                       sizeof(api->tab_last_restore_id) &&
      api->tab_last_restore_id) {
    return api->tab_last_restore_id(window);
  }
#endif
  return 0;
}

static inline int32_t BarkTabRestoreClosed(const struct BarcBridge *api,
                                           int32_t window, int32_t restore_id,
                                           int foreground) {
#ifdef BARC_HAS_TAB_RESTORE
  if (api->size >= offsetof(struct BarcBridge, tab_restore_closed) +
                       sizeof(api->tab_restore_closed) &&
      api->tab_restore_closed) {
    return api->tab_restore_closed(window, restore_id, foreground);
  }
#endif
  return 0;
}
