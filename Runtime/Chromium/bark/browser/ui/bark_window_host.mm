#include "bark/browser/ui/native_space_page.h"
#include "bark/browser/ui/bark_window_host.h"

#import <AppKit/AppKit.h>

#include <algorithm>
#include <utility>

#include "bark/bridge/barc_bridge.h"
#include "bark/bridge/barc_runtime_startup.h"
#include "bark/browser/ui/bark_browser_window.h"
#include "bark/browser/ui/bark_command_policy.h"
#include "bark/browser/ui/bark_native_widget_mac.h"
#include "bark/browser/ui/bark_window_factory.h"
#include "base/apple/foundation_util.h"
#include "base/auto_reset.h"
#include "base/command_line.h"
#include "base/containers/flat_set.h"
#include "base/functional/bind.h"
#include "base/memory/weak_ptr.h"
#include "base/task/sequenced_task_runner.h"
#include "chrome/browser/devtools/devtools_window.h"
#include "chrome/browser/enterprise/data_protection/data_protection_navigation_controller.h"
#include "chrome/browser/lifetime/browser_shutdown.h"
#include "chrome/browser/ui/accelerator_table.h"
#include "chrome/browser/ui/browser_commands.h"
#include "chrome/browser/ui/browser_element_identifiers.h"
#include "chrome/browser/ui/browser_init_state.h"
#include "chrome/browser/ui/tabs/tab_strip_model.h"
#include "chrome/browser/ui/views/bubble_anchor_util_views.h"
#include "chrome/browser/ui/views/chrome_layout_provider.h"
#include "components/enterprise/buildflags/buildflags.h"
#include "content/public/browser/render_frame_host.h"
#include "content/public/browser/web_contents.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface.h"
#include "third_party/blink/public/mojom/frame/sudden_termination_disabler_type.mojom.h"
#include "chrome/browser/ui/browser_window_state.h"
#include "chrome/browser/ui/exclusive_access/exclusive_access_manager.h"
#include "chrome/browser/ui/exclusive_access/fullscreen_controller.h"
#include "chrome/browser/profiles/profile.h"
#include "chrome/browser/ui/global_error/global_error.h"
#include "chrome/browser/ui/global_error/global_error_service.h"
#include "chrome/browser/ui/global_error/global_error_service_factory.h"
#include "chrome/browser/ui/unload_controller.h"
#include "chrome/browser/ui/window_metadata/window_metadata_controller.h"
#include "ui/base/mojom/window_show_state.mojom.h"
#include "ui/display/screen.h"
#include "ui/views/bubble/bubble_border.h"
#include "ui/views/bubble/bubble_dialog_delegate_view.h"
#include "ui/views/controls/native/native_view_host.h"
#include "ui/views/focus/focus_manager.h"
#include "ui/views/layout/fill_layout.h"
#include "ui/views/view.h"
#include "ui/views/view_class_properties.h"
#include "ui/views/widget/widget_delegate.h"
#include "ui/views/window/client_view.h"
#include "ui/views/window/non_client_view.h"

namespace bark {

namespace {
constexpr char kBarkWindowHostKey[] = "__BARK_WINDOW_HOST__";
constexpr int kTrailingAnchorInset = 8;

// Whether closing `browser` can show a beforeunload prompt, as opposed to only
// running unload handlers.
bool MayPromptBeforeUnload(BrowserWindowInterface* browser) {
  auto* strip = browser->GetTabStripModel();
  for (int i = 0; i < strip->count(); ++i) {
    auto* contents = strip->GetWebContentsAt(i);
    if (DevToolsWindow::NeedsToInterceptBeforeUnload(contents)) {
      return true;
    }
    bool listening = false;
    contents->GetPrimaryMainFrame()->ForEachRenderFrameHost(
        [&listening](content::RenderFrameHost* frame) {
          listening |= frame->IsRenderFrameLive() &&
                       frame->GetSuddenTerminationDisablerState(
                           blink::mojom::SuddenTerminationDisablerType::
                               kBeforeUnloadHandler);
        });
    if (listening) {
      return true;
    }
  }
  return false;
}
}  // namespace

// Tells the host when the page view it last saw selected changes its frame:
// the app lays the page out again on sidebar toggle and Library without the
// window moving.
class BarkWindowHost::PageWatch {
 public:
  PageWatch(NSView* page, BarkWindowHost* host) : page_(page) {
    page.postsFrameChangedNotifications = YES;
    observer_ = [NSNotificationCenter.defaultCenter
        addObserverForName:NSViewFrameDidChangeNotification
                    object:page
                     queue:nil
                usingBlock:^(NSNotification*) {
                  host->OnSelectedPageBoundsChanged();
                }];
  }
  ~PageWatch() { [NSNotificationCenter.defaultCenter removeObserver:observer_]; }
  NSView* page() const { return page_; }

 private:
  __weak NSView* page_;
  id observer_;
};

// Gives the window's keys back when it is key again and nobody in it has them:
// to the app's view that had them, or else to the selected client's page.
// Views takes the keys from the window's views when it stops being key and
// gives them back only to its own views, and AppKit makes no window key when a
// key child, such as one of the window's dialogs, closes.
class BarkWindowHost::KeyReturn {
 public:
  KeyReturn(NSWindow* window, BarkWindowHost* host)
      : window_(window), host_(host) {
    NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
    __weak NSWindow* weak_window = window;
    resign_observer_ = [center
        addObserverForName:NSWindowDidResignKeyNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification* notification) {
                  NSWindow* resigned = notification.object;
                  if (resigned == weak_window) {
                    WindowResigned();
                  } else if (resigned == child_) {
                    ChildResigned();
                  }
                }];
    become_observer_ = [center
        addObserverForName:NSWindowDidBecomeKeyNotification
                    object:window
                     queue:nil
                usingBlock:^(NSNotification*) {
                  // Chromium sets the window's keys while it handles becoming
                  // key; give them back after it.
                  base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
                      FROM_HERE, base::BindOnce(&KeyReturn::GiveBack,
                                                weak_factory_.GetWeakPtr()));
                }];
  }
  ~KeyReturn() {
    [NSNotificationCenter.defaultCenter removeObserver:resign_observer_];
    [NSNotificationCenter.defaultCenter removeObserver:become_observer_];
  }

 private:
  bool Empty(NSResponder* responder) const {
    return responder == window_ || responder == window_.contentView;
  }

  // The new key window is known only once AppKit has finished the change.
  void WindowResigned() {
    NSResponder* responder = window_.firstResponder;
    if (auto* editor = base::apple::ObjCCast<NSTextView>(responder);
        editor && editor.fieldEditor) {
      responder = base::apple::ObjCCast<NSResponder>(editor.delegate);
    }
    NSView* holder = base::apple::ObjCCast<NSView>(responder);
    holder_ =
        holder && !Empty(holder) &&
                ![holder isKindOfClass:NSClassFromString(
                                           @"RenderWidgetHostViewCocoa")]
            ? holder
            : nil;
    base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(
                       [](base::WeakPtr<KeyReturn> self) {
                         if (self &&
                             NSApp.keyWindow.parentWindow == self->window_) {
                           self->child_ = NSApp.keyWindow;
                         }
                       },
                       weak_factory_.GetWeakPtr()));
  }

  void ChildResigned() {
    base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(
                       [](base::WeakPtr<KeyReturn> self) {
                         if (self && !NSApp.keyWindow &&
                             NSApp.active && self->window_.visible &&
                             !self->window_.miniaturized) {
                           [self->window_ makeKeyWindow];
                         }
                       },
                       weak_factory_.GetWeakPtr()));
  }

  void GiveBack() {
    NSView* holder = holder_;
    holder_ = nil;
    child_ = nil;
    if (!window_.keyWindow || !Empty(window_.firstResponder)) {
      return;
    }
    if (holder && holder.window == window_ &&
        [window_ makeFirstResponder:holder]) {
      return;
    }
    host_->FocusSelectedPage();
  }

  __weak NSWindow* window_;
  raw_ptr<BarkWindowHost> host_;
  // The app's view that had the keys when the window stopped being key.
  __weak NSView* holder_ = nil;
  // The child window that took the keys from the window.
  __weak NSWindow* child_ = nil;
  id resign_observer_ = nil;
  id become_observer_ = nil;
  base::WeakPtrFactory<KeyReturn> weak_factory_{this};
};

// AppKit's close button asks the client view before closing the NSWindow; the
// host answers by running its clients' close, which may prompt.
class BarkWindowHost::ClientView : public views::ClientView {
 public:
  ClientView(views::Widget* widget,
             views::View* contents,
             BarkWindowHost* host)
      : views::ClientView(widget, contents), host_(host) {}

  views::CloseRequestResult OnWindowCloseRequested() override {
    host_->OnCloseRequested(views::Widget::ClosedReason::kCloseButtonClicked);
    return views::CloseRequestResult::kCannotClose;
  }

 private:
  raw_ptr<BarkWindowHost> host_;
};

class BarkWindowHost::Delegate : public views::WidgetDelegate {
 public:
  explicit Delegate(BarkWindowHost* host) : host_(host) {
    SetCanResize(true);
    SetCanMaximize(true);
    SetCanFullscreen(true);
    SetCanMinimize(true);
  }

  bool ShouldSaveWindowPlacement() const override {
    auto* browser = Browser();
    return browser && !host_->widget()->IsFullscreen() &&
           chrome::ShouldSaveWindowPlacement(browser);
  }
  void SaveWindowPlacement(const gfx::Rect& bounds,
                           ui::mojom::WindowShowState show_state) override {
    views::WidgetDelegate::SaveWindowPlacement(bounds, show_state);
    if (auto* browser = Browser()) {
      chrome::SaveWindowPlacement(browser, bounds, show_state);
    }
  }
  bool GetSavedWindowPlacement(
      const views::Widget* widget,
      gfx::Rect* bounds,
      ui::mojom::WindowShowState* show_state) const override {
    auto* browser = Browser();
    if (!browser) {
      return false;
    }
    chrome::GetSavedWindowBoundsAndShowState(browser, bounds, show_state);
    if (browser->GetType() == BrowserWindowInterface::TYPE_POPUP ||
        browser->GetType() == BrowserWindowInterface::TYPE_APP_POPUP) {
      const gfx::Rect requested =
          BrowserInitState::From(browser)->override_bounds();
      if (!requested.IsEmpty()) {
        // WindowSizer has already constrained the position. Keep the original
        // request so a fully offscreen popup can use its nearest display.
        *bounds = requested;
        chrome::internal::UpdateWindowBoundsAndShowStateFromCommandLine(
            *base::CommandLine::ForCurrentProcess(), bounds, show_state);
      }
      // Popup bounds describe an outer origin and an inner size. The compact
      // root reserves its header when mounted.
      bounds->set_size(widget->non_client_view()
                           ->GetWindowBoundsForClientBounds(*bounds)
                           .size());
      *bounds = ConstrainCompactBounds(*bounds, *display::Screen::Get());
      *show_state = ui::mojom::WindowShowState::kNormal;
    }
    return true;
  }
  views::ClientView* CreateClientView(views::Widget* widget) override {
    return new ClientView(widget, TransferOwnershipOfContentsView(), host_);
  }
  std::u16string GetWindowTitle() const override {
    auto* browser = Browser();
    return browser ? WindowMetadataController::From(browser)
                         ->GetWindowTitleForCurrentTab(true)
                   : std::u16string();
  }

 private:
  BrowserWindowInterface* Browser() const {
    auto* selected = host_->selected();
    return selected ? selected->browser() : nullptr;
  }

  raw_ptr<BarkWindowHost> host_;
};

// static
BarkWindowHost* BarkWindowHost::ForBrowser(
    const BrowserWindowInterface* browser) {
  auto* window = BarkBrowserWindow::FromBrowser(browser);
  return window ? window->host() : nullptr;
}

// static
BarkWindowHost* BarkWindowHost::ForNativeWindow(gfx::NativeWindow window) {
  auto* widget = window ? views::Widget::GetWidgetForNativeWindow(window)
                        : nullptr;
  return widget ? static_cast<BarkWindowHost*>(
                      widget->GetNativeWindowProperty(kBarkWindowHostKey))
                : nullptr;
}

gfx::Rect BarkWindowHost::ConstrainCompactBounds(
    gfx::Rect bounds,
    const display::Screen& screen) {
  const auto& displays = screen.GetAllDisplays();
  if (displays.empty()) {
    return bounds;
  }
  display::Display target = screen.GetDisplayMatching(bounds);
  if (!target.bounds().Intersects(bounds)) {
    target = *std::ranges::min_element(
        displays, {}, [&bounds](const display::Display& display) {
          return display.bounds().ManhattanInternalDistance(bounds);
        });
  }
  if (!target.work_area().IsEmpty()) {
    bounds.AdjustToFit(target.work_area());
  }
  return bounds;
}

BarkWindowHost::BarkWindowHost(BarkBrowserWindow* first_client)
    : physical_group_(
          static_cast<uint64_t>(first_client->browser()->GetSessionID().id())),
      selected_(first_client),
      delegate_(std::make_unique<Delegate>(this)),
      widget_(std::make_unique<views::Widget>()) {
  clients_.push_back(first_client);
  auto contents = std::make_unique<views::View>();
  contents->SetLayoutManager(std::make_unique<views::FillLayout>());
  root_host_ =
      contents->AddChildView(std::make_unique<views::NativeViewHost>());
  for (auto* anchor : {&leading_anchor_, &trailing_anchor_, &page_anchor_,
                       &unselected_anchor_}) {
    *anchor = contents->AddChildView(std::make_unique<views::View>());
    (*anchor)->SetProperty(views::kViewIgnoredByLayoutKey, true);
    (*anchor)->SetCanProcessEventsWithinSubtree(false);
  }
  page_anchor_->SetProperty(views::kElementIdentifierKey,
                            kTopContainerElementId);
  delegate_->SetContentsView(std::move(contents));
  views::Widget::InitParams params(
      views::Widget::InitParams::CLIENT_OWNS_WIDGET);
  params.name = "BarkWindowHost";
  auto* browser = first_client->browser();
  chrome::GetSavedWindowBoundsAndShowState(browser, &params.bounds,
                                           &params.show_state);
  if (UsesCompactHost(browser)) {
    params.show_state = ui::mojom::WindowShowState::kNormal;
  }
  params.delegate = delegate_.get();
  params.native_widget =
      new BarkNativeWidgetMac(weak_factory_.GetWeakPtr(), widget_.get());
  widget_->Init(std::move(params));
  widget_->AddObserver(this);
  widget_->SetNativeWindowProperty(kBarkWindowHostKey, this);
  for (const AcceleratorMapping& mapping : GetAcceleratorList()) {
    if (barc::ApplicationOwnsKeyCommand(mapping.command_id)) {
      continue;
    }
    widget_->GetFocusManager()->RegisterAccelerator(
        ui::Accelerator(mapping.keycode, mapping.modifiers),
        ui::AcceleratorManager::kNormalPriority, this);
  }
  key_return_ = std::make_unique<KeyReturn>(
      widget_->GetNativeWindow().GetNativeNSWindow(), this);
  ArmClose();
}

BarkWindowHost::~BarkWindowHost() {
  closing_ = true;
  key_return_.reset();
  page_watch_.reset();
  root_host_ = nullptr;
  leading_anchor_ = trailing_anchor_ = page_anchor_ = unselected_anchor_ =
      nullptr;
  if (widget_) {
    if (widget_->GetFocusManager()) {
      widget_->GetFocusManager()->UnregisterAccelerators(this);
    }
    widget_->RemoveObserver(this);
    widget_->SetNativeWindowProperty(kBarkWindowHostKey, nullptr);
  }
  widget_.reset();
  barc::ForgetAppLifetimeGroup(physical_group_);
}

bool BarkWindowHost::AddClient(BarkBrowserWindow* client) {
  if (closing_ || !widget_) {
    return false;
  }
  clients_.push_back(client);
  return true;
}

void BarkWindowHost::RemoveClient(BarkBrowserWindow* client) {
  std::erase(clients_, client);
  if (selected_ != client) {
    UpdateCaptureProtection();
    return;
  }
  CancelPendingPresentation();
  selected_ = nullptr;
  if (!clients_.empty() && !closing_) {
    SetSelected(clients_.front(), false);
  } else {
    UpdateCaptureProtection();
  }
}

bool BarkWindowHost::Select(BarkBrowserWindow* client) {
  if (closing_ || !std::ranges::contains(clients_, client) ||
      client->browser()->IsDeleteScheduled()) {
    return false;
  }
  if (client != selected_) {
    SetSelected(client, true);
  }
  return selected_ == client;
}

void BarkWindowHost::SetSelected(BarkBrowserWindow* client,
                                 bool previous_stays) {
  scoped_refptr<BarkWindowHost> keep_alive(this);
  auto previous = previous_stays && selected_ ? selected_->GetWeakPtr()
                                              : base::WeakPtr<BarkBrowserWindow>();
  auto incoming = client->GetWeakPtr();
  CancelPendingPresentation();
  selected_ = client;
  if (client->browser()->IsDeleteScheduled()) {
    return;
  }
  UpdateCaptureProtection();
  auto still_selected = [&] {
    return !closing_ && incoming && selected_ == incoming.get() &&
           !incoming->browser()->IsDeleteScheduled();
  };
  if (previous && widget_ && widget_->IsActive()) {
    previous->OnHostActivationChanged(false);
  }
  // Activation observers may already have selected a third client. The
  // outgoing profile still needs to hide its prompts if it lost selection.
  if (!closing_ && previous && previous.get() != selected_) {
    previous->browser()->NotifyNativeWindowSelectionChanged();
  }
  if (!still_selected()) {
    return;
  }
  if (widget_ && widget_->IsActive()) {
    incoming->OnHostActivationChanged(true);
    if (!still_selected()) {
      return;
    }
  }
  OnSelectedPageChanged();
  if (!still_selected()) {
    return;
  }
  incoming->browser()->NotifyNativeWindowSelectionChanged();
  if (!still_selected()) {
    return;
  }
  widget_->UpdateWindowTitle();
  fullscreen_kind_ = CurrentFullscreenKind();
  observers_.Notify(&Observer::OnFullscreenChanged,
                    incoming->browser()->GetSessionID().id(), fullscreen_kind_);
  barc::BrowserDiscoveryChanged();
}

bool BarkWindowHost::DeferPresentation(Presentation request) {
  if (root_view() && !attaching_root_) {
    return false;
  }
  if (pending_ != request) {
    pending_ = request;
    barc::BrowserDiscoveryChanged();
  }
  return true;
}

void BarkWindowHost::CancelPendingPresentation() {
  if (std::exchange(pending_, Presentation::kNone) != Presentation::kNone) {
    barc::BrowserDiscoveryChanged();
  }
}

bool BarkWindowHost::SetRootView(gfx::NativeView root) {
  NSView* view = root.GetNativeNSView();
  if (closing_ || !root_host_ || !view) {
    return false;
  }
  NSView* current = root_host_->native_view().GetNativeNSView();
  if (current) {
    return current == view;
  }
  NSWindow* window = widget_->GetNativeWindow().GetNativeNSWindow();
  if (view.window && view.window != window) {
    return false;
  }
  if (attaching_root_) {
    return false;
  }
  scoped_refptr<BarkWindowHost> keep_alive(this);
  {
    base::AutoReset<bool> attaching(&attaching_root_, true);
    root_host_->Attach(root);
  }
  if (closing_ || !root_host_ || root_view().GetNativeNSView() != view) {
    return false;
  }
  UpdateCaptureProtection();
  const auto request = std::exchange(pending_, Presentation::kNone);
  if (request != Presentation::kNone) {
    barc::BrowserDiscoveryChanged();
    if (selected_ && !selected_->browser()->IsDeleteScheduled()) {
      if (request == Presentation::kShowInactive) {
        selected_->ShowInactive();
      } else {
        // Activating an as-yet hidden window must also order it on screen.
        selected_->Show();
      }
    }
  }
  return !closing_ && root_view().GetNativeNSView() == view;
}

gfx::NativeView BarkWindowHost::root_view() const {
  return root_host_ ? root_host_->native_view() : gfx::NativeView();
}

bool BarkWindowHost::SetChrome(double titlebar_height, double leading_inset) {
  return !closing_ && widget_ &&
         SetWindowChrome(widget_->GetNativeWindow(), titlebar_height,
                         leading_inset);
}

void BarkWindowHost::AddObserver(Observer* observer) {
  observers_.AddObserver(observer);
}

void BarkWindowHost::RemoveObserver(Observer* observer) {
  observers_.RemoveObserver(observer);
}

void BarkWindowHost::NotifyPageViewRetiring(int32_t window,
                                            int32_t tab,
                                            gfx::NativeView view) {
  observers_.Notify(&Observer::OnPageViewRetiring, window, tab, view);
#if BUILDFLAG(ENTERPRISE_SCREENSHOT_PROTECTION)
  if (!protected_mounted_pages_.empty()) {
    // The app detaches retiring views when its posted observer runs.
    base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(&BarkWindowHost::UpdateCaptureProtection,
                                  weak_factory_.GetWeakPtr()));
  }
#endif
}

void BarkWindowHost::NotifyPageCrashed(int32_t window,
                                       int32_t tab,
                                       gfx::NativeView view,
                                       bool crashed) {
  observers_.Notify(&Observer::OnPageCrashed, window, tab, view, crashed);
}

void BarkWindowHost::SetFullscreen(BarkBrowserWindow* client,
                                   bool fullscreen) {
  if (closing_ || client != selected_) {
    return;
  }
  widget_->SetFullscreen(fullscreen);
  UpdateFullscreen();
}

void BarkWindowHost::UpdateFullscreen() {
  if (closing_ || !widget_) {
    return;
  }
  const bool widget_fullscreen = widget_->IsFullscreen();
  const HostFullscreen kind = CurrentFullscreenKind();
  const bool widget_changed = widget_fullscreen != widget_fullscreen_;
  const bool kind_changed = kind != fullscreen_kind_;
  widget_fullscreen_ = widget_fullscreen;
  fullscreen_kind_ = kind;
  if (kind_changed && selected_) {
    observers_.Notify(&Observer::OnFullscreenChanged,
                      selected_->browser()->GetSessionID().id(), kind);
  }
  if (!widget_changed) {
    return;
  }
  scoped_refptr<BarkWindowHost> keep_alive(this);
  std::vector<base::WeakPtr<BarkBrowserWindow>> clients;
  for (auto& client : clients_) {
    clients.push_back(client->GetWeakPtr());
  }
  for (auto& client : clients) {
    if (client) {
      client->OnHostFullscreenChanged();
    }
  }
}

HostFullscreen BarkWindowHost::CurrentFullscreenKind() const {
  if (!widget_ || !widget_->IsFullscreen()) {
    return HostFullscreen::kNone;
  }
  auto* manager =
      selected_ ? ExclusiveAccessManager::From(selected_->browser()) : nullptr;
  return manager && manager->fullscreen_controller()->IsTabFullscreen()
             ? HostFullscreen::kPage
             : HostFullscreen::kWindow;
}

views::View* BarkWindowHost::LeadingAnchor() {
  UpdateAnchors();
  return leading_anchor_;
}

views::View* BarkWindowHost::TrailingAnchor() {
  UpdateAnchors();
  return trailing_anchor_;
}

views::View* BarkWindowHost::TrailingAnchorFor(BarkBrowserWindow* client) {
  if (client == selected_ || !unselected_anchor_) {
    return TrailingAnchor();
  }
  UpdateAnchors();
  unselected_anchor_->SetBoundsRect(trailing_anchor_->bounds());
  base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
      FROM_HERE, base::BindOnce(&BarkWindowHost::CloseUnselectedBubbles,
                                weak_factory_.GetWeakPtr()));
  return unselected_anchor_;
}

void BarkWindowHost::CloseUnselectedBubbles() {
  if (!widget_ || !unselected_anchor_) {
    return;
  }
  for (views::Widget* child :
       views::Widget::GetAllOwnedWidgets(widget_->GetNativeView())) {
    auto* bubble = child->widget_delegate()
                       ? child->widget_delegate()->AsBubbleDialogDelegate()
                       : nullptr;
    if (bubble && bubble->GetAnchorView() == unselected_anchor_) {
      child->Close();
    }
  }
}

views::View* BarkWindowHost::PageAnchor() {
  UpdateAnchors();
  return page_anchor_;
}

void BarkWindowHost::UpdateAnchors() {
  if (!page_anchor_ || !selected_) {
    return;
  }
  gfx::Rect page = selected_->GetPageBoundsInScreen();
  gfx::Point origin = page.origin();
  views::View::ConvertPointFromScreen(page_anchor_->parent(), &origin);
  page.set_origin(origin);
  // Chromium's toast hangs from the bottom of this view, up to its full
  // height below it in page full screen; the strip left off the page's foot
  // keeps the pill inside the page in both cases.
  const int toast_strip =
      ChromeLayoutProvider::Get()->GetDistanceMetric(
          DISTANCE_TOAST_BUBBLE_HEIGHT) -
      views::BubbleBorder::kShadowBlur + kTrailingAnchorInset;
  page_anchor_->SetBoundsRect(gfx::Rect(
      page.x(), page.y(), page.width(), std::max(0, page.height() - toast_strip)));
  leading_anchor_->SetBoundsRect(gfx::Rect(
      page.x() + bubble_anchor_util::kNoToolbarLeftOffset, page.y(), 0, 0));
  trailing_anchor_->SetBoundsRect(
      gfx::Rect(page.right() - kTrailingAnchorInset, page.y(), 0, 0));
}

void BarkWindowHost::WatchSelectedPage() {
  auto* contents =
      selected_ ? selected_->browser()->GetTabStripModel()->GetActiveWebContents()
                : nullptr;
  NSView* page = contents ? contents->GetNativeView().GetNativeNSView() : nil;
  if (page_watch_ && page_watch_->page() == page) {
    return;
  }
  page_watch_ = page ? std::make_unique<PageWatch>(page, this) : nullptr;
}

bool BarkWindowHost::IsPageMounted(content::WebContents* contents) const {
  if (!contents || closing_ || !widget_) {
    return false;
  }
  NSView* root = root_view().GetNativeNSView();
  NSView* page = contents->GetNativeView().GetNativeNSView();
  NSWindow* window = widget_->GetNativeWindow().GetNativeNSWindow();
  return window && root.window == window && page.window == window &&
         [page isDescendantOf:root] && !page.hiddenOrHasHiddenAncestor;
}

bool BarkWindowHost::IsSelectedPageHidden() const {
  auto* contents =
      selected_ ? selected_->browser()->GetTabStripModel()->GetActiveWebContents()
                : nullptr;
  return contents && !IsPageMounted(contents);
}

void BarkWindowHost::FocusSelectedPage() {
  if (selected_ && IsNativeSpacePageSuppressed(selected_->browser())) {
    return;
  }
  auto* contents =
      selected_ ? selected_->browser()->GetTabStripModel()->GetActiveWebContents()
                : nullptr;
  if (IsPageMounted(contents)) {
    contents->Focus();
  }
}

void BarkWindowHost::OnSelectedPageBoundsChanged() {
  if (closing_) {
    return;
  }
  UpdateAnchors();
  if (selected_) {
    selected_->OnHostBoundsChanged();
  }
}

void BarkWindowHost::OnSelectedPageChanged() {
  if (closing_) {
    return;
  }
  UpdateCaptureProtection();
  WatchSelectedPage();
  UpdateAnchors();
  if (selected_) {
    selected_->OnHostBoundsChanged();
  }
  SchedulePendingGlobalError();
}

void BarkWindowHost::SchedulePendingGlobalError() {
  if (closing_ || global_error_scheduled_)
    return;
  global_error_scheduled_ = true;
  base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
      FROM_HERE, base::BindOnce(&BarkWindowHost::ShowPendingGlobalError,
                                weak_factory_.GetWeakPtr()));
}

void BarkWindowHost::ShowPendingGlobalError() {
  global_error_scheduled_ = false;
  if (closing_ || !selected_ || !root_view() || !widget_ ||
      !widget_->IsVisible() || !widget_->IsActive()) {
    return;
  }
  auto* browser = selected_->browser();
  if (browser->IsDeleteScheduled() ||
      browser->GetType() != BrowserWindowInterface::TYPE_NORMAL ||
      browser->GetProfile()->IsOffTheRecord()) {
    return;
  }
  auto* service = GlobalErrorServiceFactory::GetForProfile(browser->GetProfile());
  if (std::ranges::any_of(service->errors(), [](const auto& error) {
        return error->GetBubbleView() != nullptr;
      })) {
    return;
  }
  if (auto* error = service->GetFirstGlobalErrorWithBubbleView()) {
    error->ShowBubbleView(browser);
  }
}

void BarkWindowHost::OnClientActiveTabChanged(BarkBrowserWindow* client) {
  if (client == selected_) {
    OnSelectedPageChanged();
  }
}

void BarkWindowHost::UpdateCaptureProtection() {
#if BUILDFLAG(ENTERPRISE_SCREENSHOT_PROTECTION)
  if (closing_ || !widget_) {
    return;
  }
  NSWindow* window = widget_->GetNativeWindow().GetNativeNSWindow();
  if (!window) {
    return;
  }
  auto is_mounted = [window](NSView* page) {
    return page.window == window && !page.hiddenOrHasHiddenAncestor;
  };

  bool allow = true;
  base::flat_set<NSView*> known_mounted_pages;
  std::vector<gfx::NativeView> protected_mounted_pages;
  for (const auto& client : clients_) {
    auto* browser = client->browser();
    auto* tabs = browser->GetTabStripModel();
    auto* next_page = client == selected_ && !IsNativeSpacePageSuppressed(browser)
                          ? tabs->GetActiveWebContents()
                          : nullptr;
    for (int i = 0; i < tabs->count(); ++i) {
      auto* contents = tabs->GetWebContentsAt(i);
      const bool restricted = enterprise_data_protection::IsScreenShareBlocked(contents);
      if (!restricted && protected_mounted_pages_.empty()) {
        continue;
      }
      gfx::NativeView view = contents->GetNativeView();
      NSView* page = view.GetNativeNSView();
      const bool mounted = is_mounted(page);
      if (mounted) {
        known_mounted_pages.insert(page);
      }
      if (restricted && (mounted || contents == next_page)) {
        allow = false;
        if (mounted) {
          protected_mounted_pages.push_back(view);
        }
      }
    }
  }
  // A retired tab's old view can still be on screen until the app removes it.
  for (const auto& view : protected_mounted_pages_) {
    NSView* page = view.GetNativeNSView();
    if (is_mounted(page) && !known_mounted_pages.contains(page)) {
      allow = false;
      protected_mounted_pages.push_back(view);
    }
  }
  protected_mounted_pages_ = std::move(protected_mounted_pages);
  if (widget_->AreScreenshotsAllowed() != allow) {
    widget_->SetAllowScreenshots(allow);
  }
#endif
}

void BarkWindowHost::OnWidgetBoundsChanged(views::Widget* widget,
                                           const gfx::Rect& new_bounds) {
  UpdateAnchors();
  for (auto& client : clients_) {
    client->OnHostBoundsChanged();
  }
}

void BarkWindowHost::OnWidgetShowStateChanged(views::Widget* widget) {
  UpdateFullscreen();
}

void BarkWindowHost::OnWidgetActivationChanged(views::Widget* widget,
                                               bool active) {
  if (selected_) {
    selected_->OnHostActivationChanged(active);
  }
  if (active)
    SchedulePendingGlobalError();
  barc::BrowserDiscoveryChanged();
}

bool BarkWindowHost::AcceleratorPressed(const ui::Accelerator& accelerator) {
  if (!CanHandleAccelerators()) {
    return false;
  }
  BrowserWindowInterface* browser = selected_->browser();
  for (const AcceleratorMapping& mapping : GetAcceleratorList()) {
    if (accelerator == ui::Accelerator(mapping.keycode, mapping.modifiers) &&
        HostWindowOffersCommand(mapping.command_id) &&
        !(barc::IsPageCommand(mapping.command_id) && IsSelectedPageHidden()) &&
        chrome::IsCommandEnabled(browser, mapping.command_id)) {
      return chrome::ExecuteCommand(browser, mapping.command_id);
    }
  }
  return false;
}

bool BarkWindowHost::CanHandleAccelerators() const {
  return !closing_ && selected_ && !selected_->browser()->IsDeleteScheduled();
}

void BarkWindowHost::OnWidgetVisibilityChanged(views::Widget* widget,
                                               bool visible) {
  if (!visible && close_warning_observation_.IsObservingSource(widget)) {
    OnCloseWarningDismissed();
  }
}

void BarkWindowHost::OnWidgetDestroying(views::Widget* widget) {
  if (close_warning_observation_.IsObservingSource(widget)) {
    OnCloseWarningDismissed();
    return;
  }
  // Every client's close is admitted before the first one loses its tabs and
  // its observers query another client of this window.
  for (auto& client : clients_) {
    UnloadController::From(client->browser())->OnNativeWindowDestroying();
  }
  close_weak_factory_.InvalidateWeakPtrs();
  close_warning_observation_.Reset();
  close_phase_ = ClosePhase::kCommitted;
  if (widget->GetFocusManager()) {
    widget->GetFocusManager()->UnregisterAccelerators(this);
  }
  closing_ = true;
  key_return_.reset();
  page_watch_.reset();
  root_host_ = nullptr;
  leading_anchor_ = trailing_anchor_ = page_anchor_ = unselected_anchor_ =
      nullptr;
}

void BarkWindowHost::OnWidgetDestroyed(views::Widget* widget) {
  if (widget != widget_.get()) {
    return;
  }
  // The native window is gone: every client closes now, without prompts.
  scoped_refptr<BarkWindowHost> keep_alive(this);
  std::vector<base::WeakPtr<BrowserWindowInterface>> browsers;
  for (auto& client : clients_) {
    browsers.push_back(client->browser()->GetWeakPtr());
  }
  for (const auto& browser : browsers) {
    if (browser && !browser->IsDeleteScheduled()) {
      auto* controller = UnloadController::From(browser.get());
      controller->CommitNativeWindowGroupClose();
      controller->set_force_skip_warning_user_on_close(true);
      controller->OnWindowClosing();
    }
  }
}

void BarkWindowHost::ArmClose() {
  widget_->MakeCloseSynchronous(base::BindOnce(
      &BarkWindowHost::OnCloseRequested, weak_factory_.GetWeakPtr()));
}

void BarkWindowHost::OnCloseRequested(views::Widget::ClosedReason reason) {
  ArmClose();
  if (closing_) {
    return;
  }
  if (clients_.size() > 1) {
    BeginPhysicalClose();
    return;
  }
  scoped_refptr<BarkWindowHost> keep_alive(this);
  std::vector<base::WeakPtr<BarkBrowserWindow>> clients;
  for (auto& client : clients_) {
    clients.push_back(client->GetWeakPtr());
  }
  for (auto& client : clients) {
    if (client) {
      client->Close();
    }
  }
}

void BarkWindowHost::BeginPhysicalClose() {
  if (close_phase_ != ClosePhase::kIdle || closing_ ||
      browser_shutdown::IsTryingToQuit()) {
    return;
  }
  for (auto& client : clients_) {
    auto* browser = client->browser();
    if (!UnloadController::From(browser)->AcquireNativeWindowGroupClose(
            base::BindOnce(&BarkWindowHost::CancelPhysicalClose,
                           close_weak_factory_.GetWeakPtr()))) {
      CancelPhysicalClose();
      return;
    }
    close_participants_.push_back(browser->GetWeakPtr());
  }
  close_phase_ = ClosePhase::kWarnings;
  close_index_ = 0;
  barc::BrowserDiscoveryChanged();
  base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
      FROM_HERE, base::BindOnce(&BarkWindowHost::ContinuePhysicalClose,
                                close_weak_factory_.GetWeakPtr()));
}

bool BarkWindowHost::CloseParticipantsAreCurrent() const {
  if (closing_ || close_participants_.size() != clients_.size()) {
    return false;
  }
  for (const auto& browser : close_participants_) {
    if (!browser || browser->IsDeleteScheduled()) {
      return false;
    }
    auto* window = BarkBrowserWindow::FromBrowser(browser.get());
    if (!window || window->host() != this ||
        !std::ranges::contains(clients_, window) ||
        UnloadController::From(browser.get())->GetBrowserClosingStatus() ==
            BrowserWindowInterface::ClosingStatus::kDeniedByPolicy) {
      return false;
    }
  }
  return true;
}

void BarkWindowHost::ContinuePhysicalClose() {
  if (close_phase_ == ClosePhase::kIdle ||
      close_phase_ == ClosePhase::kCommitted || close_waiting_) {
    return;
  }
  if (!CloseParticipantsAreCurrent()) {
    CancelPhysicalClose();
    return;
  }
  scoped_refptr<BarkWindowHost> keep_alive(this);
  auto alive = close_weak_factory_.GetWeakPtr();
  while (close_index_ < close_participants_.size()) {
    const size_t index = close_index_++;
    auto browser = close_participants_[index];
    auto* controller = UnloadController::From(browser.get());
    if (close_phase_ == ClosePhase::kWarnings) {
      bool profile_warned = false;
      for (size_t previous = 0; previous < index; ++previous) {
        profile_warned |= close_participants_[previous]->GetProfile() ==
                          browser->GetProfile();
      }
      if (profile_warned) {
        continue;
      }
      std::vector<BrowserWindowInterface*> group;
      for (const auto& participant : close_participants_) {
        group.push_back(participant.get());
      }
      int blocking_downloads = 0;
      const bool needs_warning =
          !controller->force_skip_warning_user_on_close() &&
          browser->GetProfile()->IsOffTheRecord() &&
          controller->OkToCloseWithInProgressDownloads(&blocking_downloads,
                                                       group) !=
              UnloadController::DownloadCloseType::kOk;
      if (needs_warning &&
          !Select(BarkBrowserWindow::FromBrowser(browser.get()))) {
        if (alive) {
          CancelPhysicalClose();
        }
        return;
      }
      if (!alive) {
        return;
      }
      if (!CloseParticipantsAreCurrent()) {
        CancelPhysicalClose();
        return;
      }
      close_waiting_ = true;
      const auto result = UnloadController::From(browser.get())
                              ->MaybeWarnBeforeClosing(
                                  base::BindOnce(
                                      [](base::WeakPtr<BarkWindowHost> host,
                                         size_t index,
                                         UnloadController::WarnBeforeClosingResult
                                             result) {
                                        if (host) {
                                          host->OnCloseWarning(
                                              index,
                                              result == UnloadController::
                                                            WarnBeforeClosingResult::
                                                                kOkToClose);
                                        }
                                      },
                                      close_weak_factory_.GetWeakPtr(), index),
                                  group);
      if (!alive) {
        return;
      }
      if (result == UnloadController::WarnBeforeClosingResult::kDoNotClose) {
        return;
      }
      close_waiting_ = false;
    } else {
      if (controller->TabsNeedBeforeUnloadFired() &&
          MayPromptBeforeUnload(browser.get()) &&
          !Select(BarkBrowserWindow::FromBrowser(browser.get()))) {
        if (alive) {
          CancelPhysicalClose();
        }
        return;
      }
      if (!alive) {
        return;
      }
      if (!CloseParticipantsAreCurrent()) {
        CancelPhysicalClose();
        return;
      }
      close_waiting_ = true;
      if (UnloadController::From(browser.get())
              ->RunBeforeUnloadForShutdown(
                  false,
                  base::BindRepeating(&BarkWindowHost::OnCloseBeforeUnload,
                                      close_weak_factory_.GetWeakPtr(), index),
                  UnloadController::BeforeUnloadPurpose::kNativeWindowGroup)) {
        return;
      }
      if (!alive) {
        return;
      }
      close_waiting_ = false;
    }
    if (!CloseParticipantsAreCurrent()) {
      CancelPhysicalClose();
      return;
    }
  }
  if (close_phase_ == ClosePhase::kWarnings) {
    close_phase_ = ClosePhase::kBeforeUnload;
    close_index_ = 0;
    ContinuePhysicalClose();
    return;
  }
  // A handler may have appeared while another client's prompt was showing.
  for (const auto& browser : close_participants_) {
    if (UnloadController::From(browser.get())->TabsNeedBeforeUnloadFired()) {
      close_index_ = 0;
      ContinuePhysicalClose();
      return;
    }
  }
  CommitPhysicalClose();
}

void BarkWindowHost::OnCloseWarning(size_t index, bool proceed) {
  if (close_phase_ != ClosePhase::kWarnings || !close_waiting_ ||
      close_index_ != index + 1) {
    return;
  }
  if (!proceed || !CloseParticipantsAreCurrent()) {
    CancelPhysicalClose();
    return;
  }
  auto* window =
      BarkBrowserWindow::FromBrowser(close_participants_[index].get());
  auto warning = window->pending_download_warning();
  if (warning && warning->IsVisible()) {
    // Accepting runs before the warning hides; the next prompt must not take
    // the window while this one still holds it.
    close_warning_observation_.Observe(warning.get());
    return;
  }
  OnCloseWarningDismissed();
}

void BarkWindowHost::OnCloseWarningDismissed() {
  close_warning_observation_.Reset();
  if (close_phase_ != ClosePhase::kWarnings || !close_waiting_) {
    return;
  }
  if (!CloseParticipantsAreCurrent()) {
    CancelPhysicalClose();
    return;
  }
  close_waiting_ = false;
  base::SingleThreadTaskRunner::GetCurrentDefault()->PostNonNestableTask(
      FROM_HERE, base::BindOnce(&BarkWindowHost::ContinuePhysicalClose,
                                close_weak_factory_.GetWeakPtr()));
}

void BarkWindowHost::OnCloseBeforeUnload(size_t index, bool proceed) {
  if (close_phase_ != ClosePhase::kBeforeUnload || !close_waiting_ ||
      close_index_ != index + 1) {
    return;
  }
  close_waiting_ = false;
  if (!proceed || !CloseParticipantsAreCurrent()) {
    CancelPhysicalClose();
    return;
  }
  base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
      FROM_HERE, base::BindOnce(&BarkWindowHost::ContinuePhysicalClose,
                                close_weak_factory_.GetWeakPtr()));
}

void BarkWindowHost::CommitPhysicalClose() {
  if (!CloseParticipantsAreCurrent()) {
    CancelPhysicalClose();
    return;
  }
  scoped_refptr<BarkWindowHost> keep_alive(this);
  auto alive = close_weak_factory_.GetWeakPtr();
  const auto participants = close_participants_;
  for (const auto& browser : participants) {
    UnloadController::From(browser.get())->CommitNativeWindowGroupClose();
  }
  close_phase_ = ClosePhase::kCommitted;
  barc::BrowserDiscoveryChanged();
  if (widget_ && !closing_) {
    widget_->Hide();
  }
  for (const auto& browser : participants) {
    if (!alive) {
      return;
    }
    if (browser) {
      UnloadController::From(browser.get())->OnWindowClosing();
    }
  }
}

void BarkWindowHost::CancelUncommittedClose() {
  if (close_phase_ != ClosePhase::kIdle &&
      close_phase_ != ClosePhase::kCommitted) {
    CancelPhysicalClose();
  }
}

void BarkWindowHost::CancelPhysicalClose() {
  close_warning_observation_.Reset();
  close_weak_factory_.InvalidateWeakPtrs();
  scoped_refptr<BarkWindowHost> keep_alive(this);
  auto cancellation = close_weak_factory_.GetWeakPtr();
  const auto participants = std::exchange(close_participants_, {});
  close_index_ = 0;
  close_waiting_ = false;
  close_phase_ = ClosePhase::kIdle;
  for (const auto& browser : participants) {
    if (browser && !browser->IsDeleteScheduled()) {
      UnloadController::From(browser.get())->CancelNativeWindowGroupClose();
      if (!cancellation) {
        return;
      }
    }
  }
  barc::BrowserDiscoveryChanged();
  // Every client is idle again before any of them reports the refusal, whose
  // observers may close this window.
  for (const auto& browser : participants) {
    if (browser && !browser->IsDeleteScheduled()) {
      UnloadController::From(browser.get())
          ->NotifyWindowCloseCancelled(
              BrowserWindowInterface::ClosingStatus::kDeniedByUser);
      if (!cancellation || close_phase_ != ClosePhase::kIdle) {
        return;
      }
    }
  }
}

}  // namespace bark
