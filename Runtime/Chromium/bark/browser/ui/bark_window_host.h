#ifndef BARK_BROWSER_UI_BARK_WINDOW_HOST_H_
#define BARK_BROWSER_UI_BARK_WINDOW_HOST_H_

#include <stdint.h>

#include <memory>
#include <vector>

#include "base/memory/raw_ptr.h"
#include "base/memory/ref_counted.h"
#include "base/memory/weak_ptr.h"
#include "base/observer_list.h"
#include "base/observer_list_types.h"
#include "base/scoped_observation.h"
#include "ui/base/accelerators/accelerator.h"
#include "ui/gfx/geometry/point.h"
#include "ui/gfx/native_ui_types.h"
#include "ui/views/widget/widget.h"
#include "ui/views/widget/widget_observer.h"

class BrowserWindowInterface;

namespace content {
class WebContents;
}

namespace display {
class Screen;
}

namespace views {
class NativeViewHost;
class View;
}  // namespace views

namespace bark {

class BarkBrowserWindow;

enum class HostFullscreen { kNone, kWindow, kPage };

// One physical window. It owns the views::Widget, the NSWindow behind it and
// the one view host that shows the app's root NSView. Every BarkBrowserWindow
// shown in the window holds a reference; the last one to go closes it.
class BarkWindowHost : public base::RefCounted<BarkWindowHost>,
                       public views::WidgetObserver,
                       public ui::AcceleratorTarget {
 public:
  class Observer : public base::CheckedObserver {
   public:
    // Sent before `tab`'s page view leaves this window: the tab is closing,
    // moving to another window or replacing its contents. `window` is the
    // session id of the client that held the tab.
    virtual void OnPageViewRetiring(int32_t window,
                                    int32_t tab,
                                    gfx::NativeView view) {}
    // `window` is the selected client's session id.
    virtual void OnFullscreenChanged(int32_t window, HostFullscreen kind) {}
    // `tab`'s renderer died (`crashed`) or its page has one again.
    virtual void OnPageCrashed(int32_t window,
                               int32_t tab,
                               gfx::NativeView view,
                               bool crashed) {}
  };

  static BarkWindowHost* ForBrowser(const BrowserWindowInterface* browser);
  static BarkWindowHost* ForNativeWindow(gfx::NativeWindow window);

  static gfx::Rect ConstrainCompactBounds(gfx::Rect bounds,
                                          const display::Screen& screen);

  explicit BarkWindowHost(BarkBrowserWindow* first_client);
  BarkWindowHost(const BarkWindowHost&) = delete;
  BarkWindowHost& operator=(const BarkWindowHost&) = delete;

  views::Widget* widget() { return widget_.get(); }
  const views::Widget* widget() const { return widget_.get(); }
  uint64_t physical_group() const { return physical_group_; }

  BarkBrowserWindow* selected() const { return selected_; }
  const std::vector<raw_ptr<BarkBrowserWindow>>& clients() const {
    return clients_;
  }
  // False once the window is closing.
  bool AddClient(BarkBrowserWindow* client);
  void RemoveClient(BarkBrowserWindow* client);
  // Makes `client` the one the window shows and answers for: lookups by
  // window, activation, the title and full-screen events follow it.
  bool Select(BarkBrowserWindow* client);

  enum class Presentation { kNone, kShow, kShowInactive, kActivate };
  // A host becomes presentable when the app's root is attached. Before then
  // the selected client's most recent presentation request is retained.
  bool DeferPresentation(Presentation request);
  void CancelPendingPresentation();
  bool awaiting_admission() const { return pending_ != Presentation::kNone; }

  // The app's root view is set once. Setting the same view again succeeds; a
  // different one is refused.
  bool SetRootView(gfx::NativeView root);
  gfx::NativeView root_view() const;

  // Places the traffic lights; see bark::SetWindowChrome.
  bool SetChrome(double titlebar_height, double leading_inset);

  // True once the widget began closing for good; no client may reopen it.
  bool closing() const { return closing_; }

  // A close of every client of the window is asking its warnings and prompts,
  // or has been accepted and is closing the clients.
  bool HasPhysicalClosePending() const {
    return close_phase_ != ClosePhase::kIdle;
  }
  bool IsPhysicalCloseCommitted() const {
    return close_phase_ == ClosePhase::kCommitted;
  }
  // A client closing on its own ends a group close that has not committed.
  void CancelUncommittedClose();

  void AddObserver(Observer* observer);
  void RemoveObserver(Observer* observer);
  void NotifyPageViewRetiring(int32_t window, int32_t tab, gfx::NativeView view);
  void NotifyPageCrashed(int32_t window,
                         int32_t tab,
                         gfx::NativeView view,
                         bool crashed);
  base::WeakPtr<BarkWindowHost> GetWeakPtr() {
    return weak_factory_.GetWeakPtr();
  }

  // Applies a full-screen request from a client's exclusive-access context.
  void SetFullscreen(BarkBrowserWindow* client, bool fullscreen);
  HostFullscreen fullscreen_kind() const { return fullscreen_kind_; }
  // Reads the window's and the selected client's full-screen state again.
  void UpdateFullscreen();

  // Views bubbles hang from, placed on the selected client's page. Null once
  // the widget is gone. Leading: no size, at the page's top-left past the
  // toolbar offset. Trailing: no size, at its top-right, 8 pt in. Page: its
  // rectangle, which toasts read as the top container.
  views::View* LeadingAnchor();
  views::View* TrailingAnchor();
  // The trailing anchor for `client`'s bubbles. A client that is not selected
  // gets one whose bubbles close as soon as they show.
  views::View* TrailingAnchorFor(BarkBrowserWindow* client);
  views::View* PageAnchor();
  // The selected client's page was replaced or its selection changed.
  void OnSelectedPageChanged();
  // The selected client's page moved or resized (e.g. Library swipe, split drag).
  void OnSelectedPageBoundsChanged();
  void OnClientActiveTabChanged(BarkBrowserWindow* client);
  void UpdateCaptureProtection();

  // Includes visible split panes and Peek. Callers that need the active tab
  // must also verify its logical client and selection.
  bool IsPageMounted(content::WebContents* contents) const;

  // Gives the keys to the selected client's active page, if it is shown in
  // this window.
  void FocusSelectedPage();

  // The app has hidden the selected client's active page or not placed it in
  // this window, so commands that act on the page do not reach it.
  bool IsSelectedPageHidden() const;

  // ui::AcceleratorTarget: the Chromium accelerators the app does not own, run
  // on the selected client.
  bool AcceleratorPressed(const ui::Accelerator& accelerator) override;
  bool CanHandleAccelerators() const override;

  // views::WidgetObserver:
  void OnWidgetBoundsChanged(views::Widget* widget,
                             const gfx::Rect& new_bounds) override;
  void OnWidgetShowStateChanged(views::Widget* widget) override;
  void OnWidgetActivationChanged(views::Widget* widget, bool active) override;
  void OnWidgetVisibilityChanged(views::Widget* widget, bool visible) override;
  void OnWidgetDestroying(views::Widget* widget) override;
  void OnWidgetDestroyed(views::Widget* widget) override;

 private:
  friend class base::RefCounted<BarkWindowHost>;
  class ClientView;
  class Delegate;
  ~BarkWindowHost() override;

  class PageWatch;
  class KeyReturn;

  void UpdateAnchors();
  void CloseUnselectedBubbles();
  void WatchSelectedPage();
  void ArmClose();
  void OnCloseRequested(views::Widget::ClosedReason reason);
  void SetSelected(BarkBrowserWindow* client, bool previous_stays);
  HostFullscreen CurrentFullscreenKind() const;

  enum class ClosePhase { kIdle, kWarnings, kBeforeUnload, kCommitted };
  // Closes every client once each one's download warning and beforeunload
  // prompts agreed; one refusal keeps them all.
  void BeginPhysicalClose();
  void ContinuePhysicalClose();
  bool CloseParticipantsAreCurrent() const;
  void OnCloseWarning(size_t index, bool proceed);
  void OnCloseWarningDismissed();
  void OnCloseBeforeUnload(size_t index, bool proceed);
  void CommitPhysicalClose();
  void CancelPhysicalClose();

  const uint64_t physical_group_;
  std::vector<raw_ptr<BarkBrowserWindow>> clients_;
  raw_ptr<BarkBrowserWindow> selected_ = nullptr;
  std::unique_ptr<Delegate> delegate_;
  std::unique_ptr<views::Widget> widget_;
  raw_ptr<views::NativeViewHost> root_host_ = nullptr;
  raw_ptr<views::View> leading_anchor_ = nullptr;
  raw_ptr<views::View> trailing_anchor_ = nullptr;
  raw_ptr<views::View> page_anchor_ = nullptr;
  raw_ptr<views::View> unselected_anchor_ = nullptr;
  std::unique_ptr<PageWatch> page_watch_;
  std::unique_ptr<KeyReturn> key_return_;
  std::vector<gfx::NativeView> protected_mounted_pages_;
  Presentation pending_ = Presentation::kNone;
  bool attaching_root_ = false;
  bool closing_ = false;
  ClosePhase close_phase_ = ClosePhase::kIdle;
  std::vector<base::WeakPtr<BrowserWindowInterface>> close_participants_;
  size_t close_index_ = 0;
  bool close_waiting_ = false;
  base::ScopedObservation<views::Widget, views::WidgetObserver>
      close_warning_observation_{this};
  bool widget_fullscreen_ = false;
  HostFullscreen fullscreen_kind_ = HostFullscreen::kNone;
  base::ObserverList<Observer> observers_;
  void SchedulePendingGlobalError();
  void ShowPendingGlobalError();
  bool global_error_scheduled_ = false;

  base::WeakPtrFactory<BarkWindowHost> close_weak_factory_{this};
  base::WeakPtrFactory<BarkWindowHost> weak_factory_{this};
};

}  // namespace bark

#endif  // BARK_BROWSER_UI_BARK_WINDOW_HOST_H_
