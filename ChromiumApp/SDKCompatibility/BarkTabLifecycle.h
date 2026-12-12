// Licensed under GPL-3.0. See LICENSE.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <BarcChromium/barc_bridge_api.h>

enum {
  BARK_TAB_EVENT_FIRST_VISUALLY_NON_EMPTY_PAINT = 12
};

typedef struct BarkTabLifecycleSnapshot {
  int32_t stage;             // 0 = live, 1 = frozen, 2 = discarded
  uint32_t protection_flags; // Bitmask of BarcTabProtectionFlags
  int32_t auto_discardable;  // 0 or 1
} BarkTabLifecycleSnapshot;

static inline int BarkReadTabLifecycleState(const struct BarcBridge *api,
                                            int32_t window, int32_t tab,
                                            BarkTabLifecycleSnapshot *out_snapshot) {
  if (!out_snapshot) return 0;
#ifdef BARC_HAS_TAB_LIFECYCLE
  if (api->size >= offsetof(struct BarcBridge, tab_lifecycle_state) +
                       sizeof(api->tab_lifecycle_state) &&
      api->tab_lifecycle_state) {
    BarcTabLifecycleState raw = {.size = sizeof(BarcTabLifecycleState)};
    if (api->tab_lifecycle_state(window, tab, &raw) == 1) {
      out_snapshot->stage = raw.stage;
      out_snapshot->protection_flags = raw.protection_flags;
      out_snapshot->auto_discardable = raw.auto_discardable;
      return 1;
    }
  }
#endif
  return 0;
}

static inline int BarkSetTabAutoDiscardable(const struct BarcBridge *api,
                                            int32_t window, int32_t tab,
                                            int auto_discardable) {
#ifdef BARC_HAS_TAB_LIFECYCLE
  if (api->size >= offsetof(struct BarcBridge, tab_set_auto_discardable) +
                       sizeof(api->tab_set_auto_discardable) &&
      api->tab_set_auto_discardable) {
    return api->tab_set_auto_discardable(window, tab, auto_discardable);
  }
#endif
  return 0;
}

static inline int BarkDiscardTab(const struct BarcBridge *api,
                                 int32_t window, int32_t tab) {
#ifdef BARC_HAS_TAB_LIFECYCLE
  if (api->size >= offsetof(struct BarcBridge, tab_discard) +
                       sizeof(api->tab_discard) &&
      api->tab_discard) {
    return api->tab_discard(window, tab);
  }
#endif
  return 0;
}
