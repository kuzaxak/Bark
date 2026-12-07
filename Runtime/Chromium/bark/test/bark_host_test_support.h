#ifndef BARK_TEST_BARK_HOST_TEST_SUPPORT_H_
#define BARK_TEST_BARK_HOST_TEST_SUPPORT_H_

#include <stdint.h>

#include <utility>
#include <vector>

#import <AppKit/AppKit.h>

class BrowserWindowInterface;

namespace bark::test {

// The app's root view in the physical window of `browser`, attached on first
// use as the app attaches it before it shows a page.
NSView* HostRoot(BrowserWindowInterface* browser);

// Shows the active page of `browser` the way the app shows a selected
// client: its page view alone fills the root, and the page placed before it
// leaves the window.
void MountSelectedHostPage(BrowserWindowInterface* browser);

// Selects `window` in its physical window, then shows its active page.
void SelectAndMountPage(int32_t window);

// Puts `page` in `root` at `frame` as the app places a page it shows.
// Chromium hides the view of a page it creates in the background; the app
// unhides every page it places.
void PlacePage(NSView* root,
               NSView* page,
               NSRect frame,
               NSAutoresizingMaskOptions resizing = NSViewNotSizable);

// Clicks the middle of `view` with real mouse events, as a person does. The
// view's window must be key and the fixture must have enabled ui_controls.
bool ClickInView(NSView* view);

// Lays out the page views of `panes`, each a (window, tab) pair, side by side
// or stacked in the root of `browser`'s physical window, as the app shows a
// split. Other pages placed before leave the window; a page that stays is
// moved, not taken out. Returns the views in order.
std::vector<NSView*> PlacePanes(
    BrowserWindowInterface* browser,
    const std::vector<std::pair<int32_t, int32_t>>& panes,
    bool stacked = false);

}  // namespace bark::test

#endif  // BARK_TEST_BARK_HOST_TEST_SUPPORT_H_
