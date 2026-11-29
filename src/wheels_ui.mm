// The wheels' screen side: a transparent window of their own over the game's,
// there only while a wheel is open (the game's window is never touched, so
// macOS keeps showing its frames directly the rest of the time). The scene
// behind an open wheel is blurred by the window server, like Liberty
// Loadout's background blur, under the wheel's own wash.
//
// Also the keyboard and mouse: Tab opens a wheel (the game never sees Tab),
// and while a wheel opened from the keyboard is up, the mouse aims it.

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>

#include <atomic>
#include <mutex>

#include "spotify_tap.h"
#include "wheels.h"

using spotify_radio::Log;

@interface SRWheelView : NSView
@end
@implementation SRWheelView
- (NSView*)hitTest:(NSPoint)point {
  return nil;  // never takes the mouse
}
- (BOOL)isOpaque {
  return NO;
}
@end

namespace wheels {
namespace {

NSWindow* g_game = nil;
NSPanel* g_window = nil;
NSVisualEffectView* g_blur = nil;
CALayer* g_layer = nil;

std::mutex g_mu;
wheel_draw::View g_view;
uint64_t g_version = 0;
std::atomic<bool> g_shown{false};
std::atomic<bool> g_rendering{false};
std::atomic<uint64_t> g_drawn{0};
CGSize g_size = CGSizeMake(1440, 900);
double g_scale = 2;

dispatch_queue_t Queue() {
  static dispatch_queue_t q = dispatch_queue_create("spotify-radio.wheels", DISPATCH_QUEUE_SERIAL);
  return q;
}

NSWindow* GameWindow() {
  if (g_game) return g_game;
  int n = 0;
  if (SDL_Window** wins = SDL_GetWindows(&n)) {
    for (int i = 0; i < n && !g_game; i++) {
      void* p = SDL_GetPointerProperty(SDL_GetWindowProperties(wins[i]), SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, nullptr);
      if (p) g_game = (__bridge NSWindow*)p;
    }
    SDL_free(wins);
  }
  return g_game;
}

bool EnsureWindow() {
  NSWindow* game = GameWindow();
  if (!game) return false;
  if (g_window) return true;
  g_window = [[NSPanel alloc] initWithContentRect:game.frame
                                        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                          backing:NSBackingStoreBuffered
                                            defer:YES];
  g_window.opaque = NO;
  g_window.backgroundColor = NSColor.clearColor;
  g_window.hasShadow = NO;
  g_window.ignoresMouseEvents = YES;
  g_window.releasedWhenClosed = NO;
  g_window.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle |
                                NSWindowCollectionBehaviorTransient;
  NSView* root = [[SRWheelView alloc] initWithFrame:NSMakeRect(0, 0, game.frame.size.width, game.frame.size.height)];
  root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  root.wantsLayer = YES;
  g_window.contentView = root;
  g_blur = [[NSVisualEffectView alloc] initWithFrame:root.bounds];
  g_blur.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  g_blur.blendingMode = NSVisualEffectBlendingModeBehindWindow;
  g_blur.material = NSVisualEffectMaterialFullScreenUI;
  g_blur.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
  g_blur.state = NSVisualEffectStateActive;
  [root addSubview:g_blur];
  NSView* top = [[SRWheelView alloc] initWithFrame:root.bounds];
  top.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  top.wantsLayer = YES;
  [root addSubview:top];
  g_layer = [CALayer layer];
  g_layer.contentsGravity = kCAGravityResize;
  g_layer.frame = top.layer.bounds;
  g_layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
  [top.layer addSublayer:g_layer];
  Log("wheels: ready over the game's window\n");
  return true;
}

void NoteSize() {
  if (!g_window) return;
  std::lock_guard<std::mutex> l(g_mu);
  g_size = g_window.contentView.bounds.size;
  g_scale = g_window.backingScaleFactor > 0 ? g_window.backingScaleFactor : 2;
}

void Render() {
  if (!g_shown.load() || g_rendering.exchange(true)) return;
  dispatch_async(Queue(), ^{
    @autoreleasepool {
      wheel_draw::View v;
      uint64_t version;
      CGSize size;
      double scale;
      {
        std::lock_guard<std::mutex> l(g_mu);
        v = g_view;
        version = g_version;
        size = g_size;
        scale = g_scale;
      }
      if (version == g_drawn.load()) {
        g_rendering.store(false);
        return;
      }
      g_drawn.store(version);
      CGImageRef img = wheel_draw::Render(v, size.width, size.height, scale);
      dispatch_async(dispatch_get_main_queue(), ^{
        if (img && g_shown.load()) {
          [CATransaction begin];
          [CATransaction setDisableActions:YES];
          g_layer.contentsScale = scale;
          g_layer.contents = (__bridge id)img;
          [CATransaction commit];
        }
        if (img) CGImageRelease(img);
        g_rendering.store(false);
        // Something newer came meanwhile: draw that too.
        bool again;
        {
          std::lock_guard<std::mutex> l(g_mu);
          again = g_version != g_drawn.load();
        }
        if (again) Render();
      });
    }
  });
}

}  // namespace

void ShowView(const wheel_draw::View& v) {
  {
    std::lock_guard<std::mutex> l(g_mu);
    g_view = v;
    g_version++;
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    @autoreleasepool {
      if (!g_shown.load()) {
        if (!EnsureWindow()) return;
        [g_window setFrame:g_game.frame display:NO];
        NoteSize();
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        g_layer.contents = nil;
        [CATransaction commit];
        g_window.alphaValue = 0;
        if (g_window.parentWindow != g_game) [g_game addChildWindow:g_window ordered:NSWindowAbove];
        [g_window orderFront:nil];
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext* ctx) {
          ctx.duration = 0.10;
          g_window.animator.alphaValue = 1;
        }];
        g_drawn.store(0);
        g_shown.store(true);
      }
      Render();
    }
  });
}

void HideView() {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!g_shown.exchange(false) || !g_window) return;
    g_layer.contents = nil;  // the picture's memory goes while closed
    if (g_window.parentWindow) [g_window.parentWindow removeChildWindow:g_window];
    [g_window orderOut:nil];
  });
}

bool OnEvent(SDL_Event* e) {
  static bool tab_ours = false;
  static bool buttons_ours[8] = {};
  switch (e->type) {
    case SDL_EVENT_KEY_DOWN:
    case SDL_EVENT_KEY_UP:
      if (e->key.scancode != SDL_SCANCODE_TAB) return false;
      if (e->type == SDL_EVENT_KEY_DOWN) {
        if (e->key.mod & (SDL_KMOD_GUI | SDL_KMOD_CTRL | SDL_KMOD_ALT)) return false;
        tab_ours = true;
        KeyTab(true);
        return true;
      }
      KeyTab(false);
      if (tab_ours) {
        tab_ours = false;
        return true;
      }
      return false;
    case SDL_EVENT_MOUSE_MOTION:
      if (!TakesMouse()) return false;
      MouseMove(e->motion.xrel, e->motion.yrel);
      return true;
    case SDL_EVENT_MOUSE_BUTTON_DOWN:
      if (!TakesMouse()) return false;
      if (e->button.button < 8) buttons_ours[e->button.button] = true;
      return true;
    case SDL_EVENT_MOUSE_BUTTON_UP:
      if (e->button.button < 8 && buttons_ours[e->button.button]) {
        buttons_ours[e->button.button] = false;
        return true;
      }
      return false;
    case SDL_EVENT_MOUSE_WHEEL:
      if (!TakesMouse()) return false;
      {
        const float y = e->wheel.direction == SDL_MOUSEWHEEL_FLIPPED ? -e->wheel.y : e->wheel.y;
        if (std::fabs(y) >= 0.5f) MouseWheel(y > 0 ? -1 : 1);
      }
      return true;
    default:
      return false;
  }
}

}  // namespace wheels
