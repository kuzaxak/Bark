#include "bark/test/bark_host_test_support.h"

#include <algorithm>

#include "bark/bridge/barc_bridge_functions.h"
#include "bark/browser/ui/bark_window_host.h"
#include "base/check.h"
#include "base/check_op.h"
#include "base/test/test_future.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface.h"
#include "chrome/browser/ui/browser_window/public/global_browser_collection.h"
#include "chrome/browser/ui/tabs/tab_strip_model.h"
#include "components/sessions/core/session_id.h"
#include "components/tabs/public/tab_interface.h"
#include "ui/base/test/ui_controls.h"
#include "ui/gfx/geometry/rect.h"
#include "ui/gfx/mac/coordinate_conversion.h"

namespace bark::test {

namespace {

NSView* NewRoot() {
  return [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 800, 600)];
}

}  // namespace

NSView* HostRoot(BrowserWindowInterface* browser) {
  CHECK(browser);
  auto* host = BarkWindowHost::ForBrowser(browser);
  CHECK(host);
  if (NSView* root = host->root_view().GetNativeNSView()) {
    return root;
  }
  NSView* root = NewRoot();
  CHECK(barc_window_set_root_view(browser->GetSessionID().id(),
                                  (__bridge void*)root));
  return root;
}

void MountSelectedHostPage(BrowserWindowInterface* browser) {
  CHECK(browser);
  auto* host = BarkWindowHost::ForBrowser(browser);
  CHECK(host);
  NSView* root = host->root_view().GetNativeNSView();
  const bool needs_root = !root;
  if (needs_root) {
    root = NewRoot();
  }
  const int32_t id = browser->GetSessionID().id();
  if (auto* active = browser->GetTabStripModel()->GetActiveTab()) {
    NSView* page = (__bridge NSView*)barc_tab_native_view(
        id, active->GetHandle().raw_value());
    CHECK(page);
    for (NSView* mounted in [root.subviews copy]) {
      if (mounted != page) {
        [mounted removeFromSuperview];
      }
    }
    PlacePage(root, page, root.bounds,
              NSViewWidthSizable | NSViewHeightSizable);
  }
  if (needs_root) {
    CHECK(barc_window_set_root_view(id, (__bridge void*)root));
  }
}

void SelectAndMountPage(int32_t window) {
  CHECK_EQ(1, barc_window_select(window));
  auto* browser = GlobalBrowserCollection::GetInstance()->FindBrowserWithID(
      SessionID::FromSerializedValue(window));
  CHECK(browser);
  MountSelectedHostPage(browser);
}

void PlacePage(NSView* root,
               NSView* page,
               NSRect frame,
               NSAutoresizingMaskOptions resizing) {
  CHECK(root);
  CHECK(page);
  page.autoresizingMask = resizing;
  page.frame = frame;
  if (page.superview != root) {
    [root addSubview:page];
  }
  page.hidden = NO;
}

std::vector<NSView*> PlacePanes(
    BrowserWindowInterface* browser,
    const std::vector<std::pair<int32_t, int32_t>>& panes,
    bool stacked) {
  NSView* root = HostRoot(browser);
  std::vector<NSView*> views;
  for (const auto& [window, tab] : panes) {
    NSView* page = (__bridge NSView*)barc_tab_native_view(window, tab);
    CHECK(page);
    views.push_back(page);
  }
  for (NSView* mounted in [root.subviews copy]) {
    if (!std::ranges::contains(views, mounted)) {
      [mounted removeFromSuperview];
    }
  }
  const NSRect bounds = root.bounds;
  const CGFloat count = panes.size();
  for (size_t i = 0; i < views.size(); ++i) {
    NSView* page = views[i];
    PlacePage(root, page,
              stacked ? NSMakeRect(0, NSHeight(bounds) * (count - 1 - i) / count,
                                   NSWidth(bounds), NSHeight(bounds) / count)
                      : NSMakeRect(NSWidth(bounds) * i / count, 0,
                                   NSWidth(bounds) / count, NSHeight(bounds)));
  }
  return views;
}

bool ClickInView(NSView* view) {
  NSWindow* window = view.window;
  if (!window || !window.keyWindow) {
    return false;
  }
  const gfx::Point center =
      gfx::ScreenRectFromNSRect([window convertRectToScreen:[view convertRect:view.bounds
                                                                       toView:nil]])
          .CenterPoint();
  base::test::TestFuture<void> moved;
  if (!ui_controls::SendMouseMoveNotifyWhenDone(center.x(), center.y(),
                                                moved.GetCallback(),
                                                gfx::NativeWindow(window)) ||
      !moved.Wait()) {
    return false;
  }
  base::test::TestFuture<void> clicked;
  return ui_controls::SendMouseEventsNotifyWhenDone(
             ui_controls::LEFT, ui_controls::DOWN | ui_controls::UP,
             clicked.GetCallback(), ui_controls::kNoAccelerator,
             gfx::NativeWindow(window)) &&
         clicked.Wait();
}

}  // namespace bark::test
