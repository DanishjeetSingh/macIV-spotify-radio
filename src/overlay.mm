// The in-game Spotify overlay: press ` (the key left of 1) in the game.
//
// It is a transparent window of its own, kept above the game's while open,
// drawn with Core Graphics on its own thread; closed, it is gone and costs
// nothing (the game's window is never touched, so macOS keeps showing the
// game's frames directly). Its input comes from SDL: an event filter takes
// the keyboard and mouse while it is open, so the game does not see them,
// nor the releases of keys pressed meanwhile (keys held from before still
// get theirs, so nothing the game was holding sticks).
//
// Left: what is playing. Right: Search, Liked Songs, Playlists, Recent and
// the Queue, with playlists, albums and artists opening as their own lists.

#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>

#include <SDL3/SDL.h>
#include <dlfcn.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "soloist.h"
#include "spotify_tap.h"
#include "spotify_web.h"
#include "wheels.h"

using spotify_radio::Log;
using spotify_web::Item;

// The view the overlay's layers live in: above the game's view, never taking
// the mouse.
@interface SROverlayView : NSView
@end
@implementation SROverlayView
- (NSView*)hitTest:(NSPoint)point {
  return nil;  // never takes the mouse
}
- (BOOL)isOpaque {
  return NO;
}
@end

namespace overlay {
namespace {

// ---- The model (what the overlay shows; changed on the main thread) -------------------------

enum Tab { kSearch, kLiked, kPlaylists, kRecent, kQueue, kTabs };
const char* const kTabNames[kTabs] = {"SEARCH", "LIKED", "PLAYLISTS", "RECENT", "QUEUE"};
const char* const kTabKeys[kTabs] = {"", "liked", "playlists", "recent", "queue"};

struct Level {
  std::string key, title;
  int sel = 0, top = 0;
};

struct Model {
  bool open = false;
  int tab = kLiked;
  std::vector<Level> stack[kTabs];
  std::string query;
  bool in_field = true;  // Search: typing goes into the field
  double query_at = 0;   // when the query last changed
  std::string searched;  // the query last sent
  std::string note;      // a short message ("Added to queue")
  double note_until = 0;
  uint64_t version = 1;
};

std::mutex g_mu;
Model g_m;

double Now() {
  return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

Level& Cur(Model& m) {
  if (m.stack[m.tab].empty()) m.stack[m.tab].push_back({kTabKeys[m.tab], kTabNames[m.tab]});
  Level& l = m.stack[m.tab].back();
  if (m.tab == kSearch && m.stack[m.tab].size() == 1) l.key = m.searched.empty() ? "" : "search:" + m.searched;
  return l;
}

// The queue as a list (from the player, not the Web API).
spotify_web::Page QueuePage() {
  spotify_web::Page p;
  p.title = "Queue";
  const soloist::State st = soloist::Get();
  if (!st.track.uri.empty()) {
    Item h;
    h.kind = Item::Heading;
    h.title = "Now playing";
    p.items.push_back(h);
    Item it;
    it.uri = st.track.uri;
    it.title = st.track.title;
    it.subtitle = st.track.artist;
    it.image = st.track.cover_small;
    it.duration_ms = st.track.duration_ms;
    p.items.push_back(it);
  }
  if (!st.upcoming.empty()) {
    Item h;
    h.kind = Item::Heading;
    h.title = "Next up";
    p.items.push_back(h);
  }
  for (const soloist::Track& t : st.upcoming) {
    Item it;
    it.uri = t.uri;
    it.title = t.title;
    it.subtitle = t.artist;
    it.image = t.cover_small;
    it.duration_ms = t.duration_ms;
    p.items.push_back(it);
  }
  return p;
}

spotify_web::Page PageOf(const Level& l) {
  if (l.key == "queue") return QueuePage();
  if (l.key.empty()) return {};
  return spotify_web::Get(l.key);
}

bool Selectable(const Item& it) { return it.kind != Item::Heading; }

int FirstSelectable(const spotify_web::Page& p, int from, int dir) {
  for (int i = from; i >= 0 && i < int(p.items.size()); i += dir)
    if (Selectable(p.items[size_t(i)])) return i;
  return -1;
}

void Note(Model& m, const std::string& text) {
  m.note = text;
  m.note_until = Now() + 2.0;
}

// ---- Drawing ---------------------------------------------------------------------------------------

CGColorRef Rgb(double r, double g, double b, double a = 1) {
  static std::mutex mu;
  static std::vector<std::pair<uint64_t, CGColorRef>> cache;
  const uint64_t k = (uint64_t(r * 255) << 24) | (uint64_t(g * 255) << 16) | (uint64_t(b * 255) << 8) | uint64_t(a * 255);
  std::lock_guard<std::mutex> l(mu);
  for (auto& [kk, c] : cache)
    if (kk == k) return c;
  CGColorRef c = CGColorCreateSRGB(r, g, b, a);
  cache.push_back({k, c});
  return c;
}

CGColorRef White(double a = 1) { return Rgb(0.93, 0.93, 0.91, a); }
CGColorRef DarkText(double a = 1) { return Rgb(0.04, 0.04, 0.05, a); }
CGColorRef Accent(double a = 1) { return Rgb(0.90, 0.66, 0.23, a); }       // GTA IV Liberty City gold/amber
CGColorRef OnAirGreen(double a = 1) { return Rgb(0.42, 0.70, 0.42, a); }   // GTA IV HUD health green

// GTA IV native typography: condensed bold for headers/tabs/HUD tags, clean
// grotesque for track/artist rows.
CTFontRef Font(double size, bool bold = false, bool condensed = false) {
  static std::mutex mu;
  static std::vector<std::pair<int, CTFontRef>> cache;
  const int k = int(size * 10) * 4 + (bold ? 2 : 0) + (condensed ? 1 : 0);
  std::lock_guard<std::mutex> l(mu);
  for (auto& [kk, f] : cache)
    if (kk == k) return f;
  CFStringRef name = condensed ? CFSTR("HelveticaNeue-CondensedBold")
                               : (bold ? CFSTR("HelveticaNeue-Bold") : CFSTR("HelveticaNeue-Medium"));
  CTFontRef f = CTFontCreateWithName(name, size, nullptr);
  if (!f)
    f = CTFontCreateUIFontForLanguage(bold ? kCTFontUIFontEmphasizedSystem : kCTFontUIFontSystem,
                                      size, nullptr);
  cache.push_back({k, f});
  return f;
}

CTLineRef Line(const std::string& text, CTFontRef font, CGColorRef color) {
  NSString* s = [NSString stringWithUTF8String:text.c_str()] ?: @"";
  NSDictionary* attrs = @{
    (__bridge id)kCTFontAttributeName : (__bridge id)font,
    (__bridge id)kCTForegroundColorAttributeName : (__bridge id)color,
  };
  NSAttributedString* as = [[NSAttributedString alloc] initWithString:s attributes:attrs];
  return CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
}

double TextWidth(const std::string& text, CTFontRef font) {
  CTLineRef l = Line(text, font, White());
  const double w = CTLineGetTypographicBounds(l, nullptr, nullptr, nullptr);
  CFRelease(l);
  return w;
}

// Draws one line of text with its top at `y` (the context is flipped: y
// grows downwards), cut with "…" past `max_w`; align 0 left, 1 right, 2
// centre (x is then the right edge or the centre). Returns the width drawn.
double Text(CGContextRef c, const std::string& text, double x, double y, double max_w, CTFontRef font,
            CGColorRef color, int align = 0) {
  if (text.empty()) return 0;
  CTLineRef line = Line(text, font, color);
  double w = CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
  if (max_w > 0 && w > max_w) {
    CTLineRef dots = Line("…", font, color);
    CTLineRef cut = CTLineCreateTruncatedLine(line, max_w, kCTLineTruncationEnd, dots);
    CFRelease(dots);
    if (cut) {
      CFRelease(line);
      line = cut;
      w = CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
    }
  }
  if (align == 1) x -= w;
  if (align == 2) x -= w / 2;
  CGContextSaveGState(c);
  CGContextSetTextMatrix(c, CGAffineTransformMakeScale(1, -1));
  CGContextSetTextPosition(c, x, y + CTFontGetAscent(font));
  CTLineDraw(line, c);
  CGContextRestoreGState(c);
  CFRelease(line);
  return w;
}

void Fill(CGContextRef c, CGRect r, CGColorRef color, double radius = 0) {
  CGContextSetFillColorWithColor(c, color);
  if (radius <= 0) {
    CGContextFillRect(c, r);
    return;
  }
  CGPathRef p = CGPathCreateWithRoundedRect(r, std::min(radius, r.size.width / 2),
                                            std::min(radius, r.size.height / 2), nullptr);
  CGContextAddPath(c, p);
  CGContextFillPath(c);
  CGPathRelease(p);
}

// A cover (rounded), or a placeholder while it loads.
void Cover(CGContextRef c, const std::string& url, CGRect r, double radius) {
  CGImageRef img = spotify_web::Image(url);
  CGContextSaveGState(c);
  CGPathRef p = CGPathCreateWithRoundedRect(r, radius, radius, nullptr);
  CGContextAddPath(c, p);
  CGContextClip(c);
  CGPathRelease(p);
  if (img) {
    // Images draw upside down in the flipped context: flip them back.
    CGContextTranslateCTM(c, r.origin.x, r.origin.y + r.size.height);
    CGContextScaleCTM(c, 1, -1);
    CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
    CGContextDrawImage(c, CGRectMake(0, 0, r.size.width, r.size.height), img);
    CGImageRelease(img);
  } else {
    CGContextSetFillColorWithColor(c, White(0.08));
    CGContextFillRect(c, r);
  }
  CGContextRestoreGState(c);
}

std::string Clock(int64_t ms) {
  if (ms < 0) ms = 0;
  const int64_t s = ms / 1000;
  char buf[32];
  if (s >= 3600)
    snprintf(buf, sizeof buf, "%lld:%02lld:%02lld", s / 3600, (s / 60) % 60, s % 60);
  else
    snprintf(buf, sizeof buf, "%lld:%02lld", s / 60, s % 60);
  return buf;
}

struct Snapshot {
  Model m;
  soloist::State st;
  spotify_web::Page page;
  Level level;
  bool signed_in = false, heard = false;
  std::string signin_status;
};

constexpr double kRow = 42, kHeading = 26;

double RowHeight(const Item& it) { return it.kind == Item::Heading ? kHeading : kRow; }

// The first row to show so that `sel` is visible in a list `h` high.
int TopFor(const spotify_web::Page& p, int top, int sel, double h) {
  if (sel < 0) return std::max(0, std::min(top, int(p.items.size()) - 1));
  if (sel < top) top = sel;
  // Keep a heading just above the selection in view.
  if (top == sel && sel > 0 && p.items[size_t(sel - 1)].kind == Item::Heading) top = sel - 1;
  for (;;) {
    double y = 0;
    for (int i = top; i <= sel && i < int(p.items.size()); i++) y += RowHeight(p.items[size_t(i)]);
    if (y <= h || top >= sel) break;
    top++;
  }
  return std::max(0, top);
}

// Compact GTA IV "Now Playing" strip across the top of the docked radio panel.
void DrawNowPlayingStrip(CGContextRef c, const Snapshot& s, double x, double y, double w, double h) {
  const soloist::State& st = s.st;
  Fill(c, CGRectMake(0, y, w + 2 * x, h), Rgb(0.05, 0.055, 0.06, 0.90));
  const double art_sz = 54.0;
  const double art_y = y + (h - art_sz) / 2.0;
  const CGRect art = CGRectMake(x, art_y, art_sz, art_sz);
  if (!st.track.uri.empty()) {
    Cover(c, st.track.cover_large.empty() ? st.track.cover_small : st.track.cover_large, art, 0);
  } else {
    Fill(c, art, White(0.06));
    Text(c, "FM", x + art_sz / 2, art_y + 16, 0, Font(18, true, true), Accent(0.6), 2);
  }
  CGContextSetStrokeColorWithColor(c, White(0.18));
  CGContextSetLineWidth(c, 1);
  CGContextStrokeRect(c, CGRectInset(art, 0.5, 0.5));

  const double tx = x + art_sz + 12.0;
  const double badge_w = 70.0;
  const double tw = w - art_sz - 12.0 - badge_w;
  const bool playing = st.status == "playing" || st.status == "buffering";

  Text(c, st.track.title.empty() ? "NO TRACK SELECTED" : st.track.title, tx, art_y + 1, tw,
       Font(14, true), White());
  Text(c, st.track.artist.empty() ? "Choose a song below" : st.track.artist, tx, art_y + 19, tw,
       Font(12), White(0.62));

  // Crisp square SHF / RPT indicators on the right (GTA IV HUD badge style).
  auto badge = [&](const char* label, double bx, double by, bool on) {
    const double bw = 32.0, bh = 16.0;
    Fill(c, CGRectMake(bx, by, bw, bh), on ? Accent(0.24) : White(0.06));
    CGContextSetStrokeColorWithColor(c, on ? Accent(0.85) : White(0.16));
    CGContextSetLineWidth(c, 1);
    CGContextStrokeRect(c, CGRectMake(bx + 0.5, by + 0.5, bw - 1, bh - 1));
    Text(c, label, bx + bw / 2, by + 2, 0, Font(10, true, true), on ? Accent() : White(0.45), 2);
  };
  badge("SHF", x + w - 68, art_y + 2, st.shuffle);
  badge(st.repeat == "track" ? "RP1" : "RPT", x + w - 32, art_y + 2, st.repeat != "off");

  // Straight GTA IV progress bar + time.
  const double bar_y = art_y + 42.0;
  const double bar_w = w - art_sz - 12.0;
  const int64_t dur = st.track.duration_ms, pos = st.PositionNow();
  Fill(c, CGRectMake(tx, bar_y, bar_w, 3), White(0.16));
  if (dur > 0) {
    const double frac = std::min(1.0, double(pos) / double(dur));
    Fill(c, CGRectMake(tx, bar_y, bar_w * frac, 3), playing ? Accent() : White(0.55));
  }
  const std::string tstr = dur > 0 ? (Clock(pos) + " / " + Clock(dur))
                                   : (playing ? "LIVE" : "PAUSED");
  Text(c, tstr, x + w, art_y + 22, 0, Font(11, true, true), White(0.52), 1);

  Fill(c, CGRectMake(0, y + h - 1, w + 2 * x, 1), White(0.12));
}

// A setup step instead of the lists: a title and lines of text.
void DrawMessage(CGContextRef c, double x, double y, double w, const std::string& title,
                 const std::vector<std::string>& lines) {
  Text(c, title, x, y, w, Font(17, true, true), Accent());
  y += 28;
  for (const std::string& l : lines) {
    Text(c, l, x, y, w, Font(13), White(0.75));
    y += 22;
  }
}

void DrawList(CGContextRef c, const Snapshot& s, double x, double y, double w, double h) {
  const spotify_web::Page& p = s.page;
  if (p.items.empty()) {
    std::string msg;
    if (s.m.tab == kSearch && s.level.key.empty()) msg = "Type to search Spotify.";
    else if (p.loading || (p.version == 0 && s.level.key != "queue")) msg = "LOADING…";
    else if (!p.error.empty()) msg = p.error == "nothing found" ? "Nothing found." : "Couldn’t load (" + p.error + ").";
    else msg = s.m.tab == kQueue ? "Queue is empty." : "Nothing here yet.";
    Text(c, msg, x + 4, y + 10, w - 8, Font(13), White(0.55));
    return;
  }
  const bool focus = !(s.m.tab == kSearch && s.m.in_field && s.m.stack[kSearch].size() <= 1);
  const int sel = focus ? s.level.sel : -1;
  const int top = TopFor(p, s.level.top, sel, h);
  CGContextSaveGState(c);
  CGContextClipToRect(c, CGRectMake(0, y, w + 2 * x, h));
  double ry = y;
  for (int i = top; i < int(p.items.size()) && ry < y + h; i++) {
    const Item& it = p.items[size_t(i)];
    if (it.kind == Item::Heading) {
      Fill(c, CGRectMake(0, ry, w + 2 * x, kHeading), Rgb(0.03, 0.035, 0.04, 0.75));
      Text(c, it.title, x, ry + 6, w, Font(11.5, true, true), Accent(0.85));
      ry += kHeading;
      continue;
    }
    const bool selected = i == sel;
    const bool playing = !it.uri.empty() && it.uri == s.st.track.uri;
    if (selected) {
      // Iconic GTA IV Pause/Interaction menu solid off-white selection bar.
      Fill(c, CGRectMake(0, ry, w + 2 * x, kRow), White(0.96));
      Fill(c, CGRectMake(0, ry, 4, kRow), Accent());
    } else if ((i & 1) == 1) {
      Fill(c, CGRectMake(0, ry, w + 2 * x, kRow), White(0.025));
    }
    Cover(c, it.image, CGRectMake(x, ry + 6, 30, 30), 0);
    std::string right;
    if (it.kind == Item::Track && it.duration_ms > 0) right = Clock(it.duration_ms);
    if ((it.kind == Item::Playlist || it.kind == Item::Album) && it.count > 0)
      right = std::to_string(it.count);
    if (it.kind != Item::Track) right += right.empty() ? "›" : " ›";
    const double rw = right.empty() ? 0 : TextWidth(right, Font(11.5, true, true)) + 12;
    const double tx = x + 39, tw = w - 39 - rw;
    CGColorRef title_col = selected ? DarkText() : (playing ? Accent() : White());
    CGColorRef sub_col = selected ? DarkText(0.68) : White(0.52);
    CGColorRef right_col = selected ? DarkText(0.72) : White(0.45);
    Text(c, (playing ? "▸ " : "") + it.title, tx, ry + 6, tw, Font(13, selected || playing), title_col);
    std::string sub = it.subtitle;
    if (it.kind == Item::Playlist) sub = "Playlist" + (sub.empty() ? "" : " · " + sub);
    if (it.kind == Item::Album) sub = "Album" + (sub.empty() ? "" : " · " + sub);
    Text(c, sub, tx, ry + 23, tw, Font(11.5), sub_col);
    if (!right.empty()) Text(c, right, x + w, ry + 14, 0, Font(11.5, true, true), right_col, 1);
    ry += kRow;
  }
  CGContextRestoreGState(c);
  // Crisp thin scrollbar on right edge.
  double total = 0, before = 0;
  for (int i = 0; i < int(p.items.size()); i++) {
    total += RowHeight(p.items[size_t(i)]);
    if (i < top) before += RowHeight(p.items[size_t(i)]);
  }
  if (total > h) {
    const double bh = std::max(24.0, h * h / total);
    const double by = y + (h - bh) * std::min(1.0, before / (total - h));
    Fill(c, CGRectMake(x + w + 8, y, 2, h), White(0.08));
    Fill(c, CGRectMake(x + w + 8, by, 2, bh), Accent(0.85));
  }
}

// Renders the GTA IV docked in-game radio panel, `pw` x `ph` points at `scale` pixels per point.
CGImageRef Render(const Snapshot& s, double pw, double ph, double scale) {
  const size_t W = size_t(std::ceil(pw * scale)), H = size_t(std::ceil(ph * scale));
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef c = CGBitmapContextCreate(nullptr, W, H, 8, 0, cs,
                                         uint32_t(kCGImageAlphaPremultipliedFirst) | uint32_t(kCGBitmapByteOrder32Little));
  CGColorSpaceRelease(cs);
  if (!c) return nullptr;
  // Points, y downwards.
  CGContextTranslateCTM(c, 0, double(H));
  CGContextScaleCTM(c, scale, -scale);
  CGContextSetShouldSmoothFonts(c, false);

  // Sharp GTA IV charcoal panel background + crisp 1px border (zero rounded corners).
  Fill(c, CGRectMake(0, 0, pw, ph), Rgb(0.035, 0.038, 0.045, 0.86));

  const double pad = 14.0, w = pw - 2 * pad;
  const double header_h = 40.0, np_h = 72.0, tab_h = 30.0, footer_h = 30.0;

  // 1. Header bar: "INDEPENDENCE FM" + ON AIR indicator + 2px Liberty City amber rule.
  Fill(c, CGRectMake(0, 0, pw, header_h), Rgb(0.015, 0.018, 0.022, 0.95));
  Text(c, "INDEPENDENCE FM", pad, 9, w - 90, Font(20, true, true), White());
  const std::string air = s.heard ? "ON AIR" : "OFF AIR";
  const double air_w = TextWidth(air, Font(11.5, true, true));
  Fill(c, CGRectMake(pw - pad - air_w - 11, 16, 6, 6), s.heard ? OnAirGreen() : White(0.30));
  Text(c, air, pw - pad, 13, 0, Font(11.5, true, true), s.heard ? OnAirGreen() : White(0.45), 1);
  Fill(c, CGRectMake(0, header_h - 2, pw, 2), Accent());

  // 2. Compact Now Playing strip.
  DrawNowPlayingStrip(c, s, pad, header_h, w, np_h);

  // 3. Uppercase condensed tab strip.
  const double tab_y = header_h + np_h;
  Fill(c, CGRectMake(0, tab_y, pw, tab_h), Rgb(0.025, 0.028, 0.034, 0.92));
  const double tab_w = pw / double(kTabs);
  for (int t = 0; t < kTabs; t++) {
    const bool on = t == s.m.tab;
    const double tx0 = t * tab_w;
    if (on) {
      Fill(c, CGRectMake(tx0, tab_y, tab_w, tab_h), White(0.08));
      Fill(c, CGRectMake(tx0, tab_y + tab_h - 2, tab_w, 2), Accent());
    }
    Text(c, kTabNames[t], tx0 + tab_w / 2.0, tab_y + 8, tab_w - 6, Font(12, true, true),
         on ? White() : White(0.48), 2);
  }
  Fill(c, CGRectMake(0, tab_y + tab_h - 1, pw, 1), White(0.10));

  double y = tab_y + tab_h + 4.0;
  const soloist::State& st = s.st;
  const auto& stack = s.m.stack[s.m.tab];
  // Setup comes first: the player, its key, pairing, then the Web API login.
  if (!st.installed && !st.running) {
    DrawMessage(c, pad, y + 8, w, "GETTING SPOTIFY PLAYER…",
                {"Downloading Spotify Soloist (11 MB).", "This takes a few seconds."});
  } else if (!st.has_key) {
    DrawMessage(c, pad, y + 8, w, "SAVE YOUR SOLOIST KEY",
                {"1. Create key at developer.spotify.com/dashboard/soloist",
                 "2. Run: ./install.sh --key in macIV-spotify-radio",
                 "3. Paste the key there."});
  } else if (!st.running) {
    DrawMessage(c, pad, y + 8, w, "SPOTIFY PLAYER NOT RUNNING",
                {st.problem.empty() ? "Starting…" : st.problem, "Log: ~/Library/Logs/spotify-radio.log"});
  } else if (!st.logged_in) {
    DrawMessage(c, pad, y + 8, w, "PAIR GTA IV RADIO ONCE",
                {"Open Spotify on your phone or Mac, tap Devices,",
                 "and select “" + std::string(soloist::kDeviceName) + "”."});
  } else if (!s.signed_in && s.m.tab != kQueue) {
    DrawMessage(c, pad, y + 8, w, "SIGN IN FOR SEARCH & LIBRARY",
                {s.signin_status.empty() ? "Press Return to sign in via browser." : "Sign-in: " + s.signin_status + "…",
                 "Playback controls still work without it."});
  } else {
    if (s.m.tab == kSearch && stack.size() <= 1) {
      const CGRect field = CGRectMake(pad, y + 2, w, 30);
      Fill(c, field, White(s.m.in_field ? 0.13 : 0.06));
      CGContextSetStrokeColorWithColor(c, s.m.in_field ? Accent(0.85) : White(0.16));
      CGContextSetLineWidth(c, 1);
      CGContextStrokeRect(c, CGRectInset(field, 0.5, 0.5));
      const bool caret = s.m.in_field && std::fmod(Now(), 1.0) < 0.6;
      if (s.m.query.empty()) {
        Text(c, "Search songs, artists, playlists…", pad + 8, y + 9, w - 16, Font(13), White(0.38));
        if (caret) Fill(c, CGRectMake(pad + 8, y + 8, 2, 17), Accent());
      } else {
        const double qw = Text(c, s.m.query, pad + 8, y + 9, w - 18, Font(13), White());
        if (caret) Fill(c, CGRectMake(pad + 10 + qw, y + 8, 2, 17), Accent());
      }
      y += 38.0;
    } else if (stack.size() > 1) {
      const std::string crumb = std::string(kTabNames[s.m.tab]) + "  ›  ";
      const double cw = Text(c, crumb, pad, y + 4, 0, Font(12, true, true), White(0.45));
      Text(c, s.page.title.empty() ? s.level.title : s.page.title, pad + cw, y + 4, w - cw,
           Font(12, true, true), Accent());
      y += 26.0;
    }
    DrawList(c, s, pad, y, w, ph - footer_h - y - 2.0);
  }

  // 4. Bottom GTA IV control legend bar.
  const double fy = ph - footer_h;
  Fill(c, CGRectMake(0, fy, pw, footer_h), Rgb(0.015, 0.018, 0.022, 0.95));
  Fill(c, CGRectMake(0, fy, pw, 1), White(0.12));
  const bool show_note = !s.m.note.empty() && Now() < s.m.note_until;
  const char* legend = (s.m.tab == kSearch && s.m.in_field && stack.size() <= 1)
                           ? "TYPE SEARCH   ↓ LIST   ←→ TABS   ` CLOSE"
                           : "↵ PLAY  SPC PAUSE  G RADIO  Q QUEUE  [ ] SKIP  ` CLOSE";
  Text(c, legend, pad, fy + 9, show_note ? w - 115 : w, Font(10.5, true, true), White(0.55));
  if (show_note) Text(c, s.m.note, pw - pad, fy + 8, 110, Font(11.5, true, true), Accent(), 1);

  // Outer crisp 1px HUD border.
  CGContextSetStrokeColorWithColor(c, White(0.18));
  CGContextSetLineWidth(c, 1);
  CGContextStrokeRect(c, CGRectMake(0.5, 0.5, pw - 1, ph - 1));

  CGImageRef img = CGBitmapContextCreateImage(c);
  CGContextRelease(c);
  return img;
}

// ---- The layer over the game ----------------------------------------------------------------------

NSView* g_host = nil;     // main thread only
CALayer* g_dim = nil;
CALayer* g_panel = nil;
std::atomic<bool> g_open{false};
std::atomic<bool> g_rendering{false};
std::atomic<uint64_t> g_drawn{0};  // hash of what was last drawn
dispatch_queue_t RenderQueue() {
  static dispatch_queue_t q = dispatch_queue_create("spotify-radio.overlay", DISPATCH_QUEUE_SERIAL);
  return q;
}

NSWindow* WindowFor(SDL_WindowID id) {
  SDL_Window* w = SDL_GetWindowFromID(id);
  if (!w) return nil;
  void* p = SDL_GetPointerProperty(SDL_GetWindowProperties(w), SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, nullptr);
  return (__bridge NSWindow*)p;
}

NSWindow* g_game = nil;    // the game's window
NSPanel* g_window = nil;   // ours, over it while open

// The overlay is its own transparent window, kept above the game's as a
// child window while open and taken away when closed. The game's window
// itself is never changed: anything added to it (even hidden, even removed
// again) makes macOS composite the game's frames instead of showing them
// directly, which costs GPU time every frame.
bool EnsureHost(SDL_WindowID id) {
  NSWindow* game = id ? WindowFor(id) : nil;
  if (!game) game = g_game;
  if (!game) {
    int n = 0;
    if (SDL_Window** wins = SDL_GetWindows(&n)) {
      for (int i = 0; i < n && !game; i++) {
        void* p = SDL_GetPointerProperty(SDL_GetWindowProperties(wins[i]),
                                         SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, nullptr);
        if (p) game = (__bridge NSWindow*)p;
      }
      SDL_free(wins);
    }
  }
  if (!game) return false;
  g_game = game;
  if (!g_window) {
    g_window = [[NSPanel alloc] initWithContentRect:game.frame
                                          styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                            backing:NSBackingStoreBuffered
                                              defer:YES];
    g_window.opaque = NO;
    g_window.backgroundColor = NSColor.clearColor;
    g_window.hasShadow = NO;
    g_window.ignoresMouseEvents = YES;  // and it never takes the keyboard (borderless)
    g_window.releasedWhenClosed = NO;
    g_window.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary |
                                  NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorTransient;
    g_host = [[SROverlayView alloc] initWithFrame:NSMakeRect(0, 0, game.frame.size.width, game.frame.size.height)];
    g_host.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    g_host.wantsLayer = YES;
    g_host.layer.backgroundColor = CGColorGetConstantColor(kCGColorClear);
    g_window.contentView = g_host;
    g_dim = [CALayer layer];
    // No full-screen dim curtain: keep the live GTA IV world bright and visible
    // around the docked in-game radio panel.
    g_dim.backgroundColor = CGColorCreateSRGB(0, 0, 0, 0.0);
    g_dim.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    g_dim.frame = g_host.layer.bounds;
    g_panel = [CALayer layer];
    g_panel.contentsGravity = kCAGravityResize;
    g_panel.shadowOpacity = 0.0;
    [g_host.layer addSublayer:g_dim];
    [g_host.layer addSublayer:g_panel];
    Log("overlay: ready over the game's window\n");
  }
  return true;
}

void ShowWindow(bool show) {
  if (!g_window || !g_game) return;
  if (show) {
    [g_window setFrame:g_game.frame display:NO];
    g_dim.frame = g_host.layer.bounds;
    if (g_window.parentWindow != g_game) [g_game addChildWindow:g_window ordered:NSWindowAbove];
    [g_window orderFront:nil];
  } else {
    if (g_window.parentWindow) [g_window.parentWindow removeChildWindow:g_window];
    [g_window orderOut:nil];
  }
}

// Docked top-left like GTA IV's pause/radio menu & GTA V's Interaction Menu:
// keeps center/right gameplay completely open and clears the bottom-left radar.
CGRect PanelRect(CGSize view) {
  const double margin_x = 26.0;
  const double margin_top = 26.0;
  const double radar_clearance = 210.0;
  const double w = std::clamp(view.width * 0.31, 390.0, 456.0);
  const double max_h = std::max(320.0, view.height - margin_top - radar_clearance);
  const double h = std::min(560.0, max_h);
  // Core Animation origin is bottom-left.
  const double y = std::max(radar_clearance, view.height - margin_top - h);
  return CGRectMake(std::round(margin_x), std::round(y), std::round(w), std::round(h));
}

uint64_t Mix(uint64_t h, uint64_t v) { return (h ^ v) * 0x100000001B3ull; }

// The window's size and pixel density, noted on the main thread for the
// render thread.
std::mutex g_view_mu;
CGSize g_view = CGSizeMake(1440, 900);
double g_scale = 2;

void NoteViewSize() {
  if (!g_host) return;
  std::lock_guard<std::mutex> l(g_view_mu);
  g_view = g_host.bounds.size;
  g_scale = g_host.window.backingScaleFactor > 0 ? g_host.window.backingScaleFactor : 2;
}

// Renders on the render thread when anything shown changed, and puts the
// picture in place on the main thread.
void RequestRender(bool force = false) {
  if (!g_open.load() || g_rendering.exchange(true)) return;
  dispatch_async(RenderQueue(), ^{
    @autoreleasepool {
      Snapshot s;
      {
        std::lock_guard<std::mutex> l(g_mu);
        s.m = g_m;
        s.level = Cur(s.m);
      }
      s.st = soloist::Get();
      s.page = PageOf(s.level);
      s.signed_in = spotify_web::SignedIn();
      s.signin_status = spotify_web::SignInStatus();
      s.heard = spotify_radio::RadioHeard();
      CGSize view;
      double scale;
      {
        std::lock_guard<std::mutex> l(g_view_mu);
        view = g_view;
        scale = g_scale;
      }
      // Skip drawing what is already shown.
      uint64_t h = 1469598103934665603ull;
      h = Mix(h, s.m.version);
      h = Mix(h, s.st.version);
      h = Mix(h, spotify_web::Version());
      h = Mix(h, uint64_t(s.st.PositionNow() / 1000));
      h = Mix(h, s.heard);
      h = Mix(h, uint64_t(view.width) << 20 | uint64_t(view.height));
      h = Mix(h, s.m.in_field ? uint64_t(std::fmod(Now(), 1.0) < 0.6) : 0);
      h = Mix(h, uint64_t(Now() < s.m.note_until));
      if (!force && h == g_drawn.load()) {
        g_rendering.store(false);
        return;
      }
      g_drawn.store(h);
      const CGRect r = PanelRect(view);
      CGImageRef img = Render(s, r.size.width, r.size.height, scale);
      // Remember where the list scrolled to.
      {
        std::lock_guard<std::mutex> l(g_mu);
        Level& cur = Cur(g_m);
        const bool focus = !(g_m.tab == kSearch && g_m.in_field && g_m.stack[kSearch].size() <= 1);
        if (cur.key == s.level.key) cur.top = TopFor(s.page, cur.top, focus ? cur.sel : -1, r.size.height - 178);
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        if (g_panel && img && g_open.load()) {
          [CATransaction begin];
          [CATransaction setDisableActions:YES];
          g_panel.frame = r;
          g_panel.contentsScale = scale;
          g_panel.contents = (__bridge id)img;
          [CATransaction commit];
        }
        NoteViewSize();
        if (img) CGImageRelease(img);
        g_rendering.store(false);
      });
    }
  });
}

// While open: ticks to pick up new data, run the search, move the clock.
void Tick() {
  static dispatch_source_t timer = nullptr;
  if (timer) return;
  timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, RenderQueue());
  dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0), 150 * NSEC_PER_MSEC, 20 * NSEC_PER_MSEC);
  dispatch_source_set_event_handler(timer, ^{
    if (!g_open.load()) return;
    std::string search, more;
    {
      std::lock_guard<std::mutex> l(g_mu);
      if (g_m.query != g_m.searched && Now() - g_m.query_at > 0.35) {
        g_m.searched = g_m.query;
        g_m.version++;
        if (!g_m.query.empty()) search = "search:" + g_m.query;
        if (g_m.stack[kSearch].size() > 0) {
          g_m.stack[kSearch].resize(1);
          g_m.stack[kSearch][0].sel = 0;
          g_m.stack[kSearch][0].top = 0;
        }
      }
      // Near the end of a long list: load more of it.
      Level& cur = Cur(g_m);
      if (!cur.key.empty() && cur.key != "queue") {
        const spotify_web::Page p = spotify_web::Get(cur.key);
        if (p.more && cur.sel >= int(p.items.size()) - 15) more = cur.key;
      }
    }
    if (!search.empty()) spotify_web::Request(search);
    if (!more.empty()) spotify_web::RequestMore(more);
    RequestRender();
  });
  dispatch_resume(timer);
}

// Asks for the lists the current view shows.
void LoadCurrent() {
  std::string key;
  {
    std::lock_guard<std::mutex> l(g_mu);
    key = Cur(g_m).key;
  }
  if (!key.empty() && key != "queue" && spotify_web::SignedIn()) spotify_web::Request(key);
}

// Suppress D-pad (0x000F), L1/R1 (0x0300), and face buttons (0xF000) from
// GTA IV's XInput polling while the radio panel is open, keeping sticks and
// R2/L2 triggers live so you can still steer and drive.
void SuppressGamepadButtons(bool suppress) {
  using Fn = void (*)(uint16_t);
  static Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "RecompSetGamepadButtonMask"));
  if (fn) fn(suppress ? 0xF30Fu : 0u);
}

void SetOpen(bool open, SDL_WindowID window) {
  if (open && !EnsureHost(window)) {
    Log("overlay: no window to draw on\n");
    return;
  }
  if (!g_host) return;
  g_open.store(open);
  wheels::SetBlocked(open);
  SuppressGamepadButtons(open);
  spotify_radio::HoldPlayback(open);
  {
    std::lock_guard<std::mutex> l(g_mu);
    g_m.open = open;
    g_m.version++;
  }
  if (open) {
    NoteViewSize();
    soloist::Start();
    LoadCurrent();
    ShowWindow(true);
    NoteViewSize();
    g_drawn.store(0);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    g_panel.contents = nil;
    g_host.layer.opacity = 0;
    [CATransaction commit];
    [CATransaction begin];
    [CATransaction setAnimationDuration:0.12];
    g_host.layer.opacity = 1;
    [CATransaction commit];
    Tick();
    RequestRender(true);
  } else {
    g_panel.contents = nil;  // the picture's memory goes while closed
    ShowWindow(false);
  }
}

// ---- Keys ------------------------------------------------------------------------------------------

SDL_Keycode g_hotkey = SDLK_GRAVE;

void Move(Model& m, int delta) {
  Level& l = Cur(m);
  const spotify_web::Page p = PageOf(l);
  if (m.tab == kSearch && m.stack[kSearch].size() <= 1 && m.in_field) {
    if (delta > 0 && !p.items.empty()) {
      m.in_field = false;
      l.sel = FirstSelectable(p, 0, 1);
    }
    return;
  }
  if (p.items.empty()) return;
  int sel = std::clamp(l.sel, 0, int(p.items.size()) - 1);
  const int dir = delta > 0 ? 1 : -1;
  for (int n = std::abs(delta); n > 0; n--) {
    const int next = FirstSelectable(p, sel + dir, dir);
    if (next < 0) {
      if (dir < 0 && m.tab == kSearch && m.stack[kSearch].size() <= 1) {
        m.in_field = true;
        return;
      }
      break;
    }
    sel = next;
  }
  l.sel = sel;
}

void SwitchTab(Model& m, int dir) {
  m.tab = (m.tab + dir + kTabs) % kTabs;
  if (m.tab == kSearch && m.stack[kSearch].size() <= 1) m.in_field = true;
}

void Back(Model& m) {
  if (m.stack[m.tab].size() > 1) m.stack[m.tab].pop_back();
}

// Return on the selection: play a song, open a playlist/album/artist.
void Activate(Model& m) {
  Level& l = Cur(m);
  if (!spotify_web::SignedIn()) {
    spotify_web::SignIn();
    return;
  }
  if (m.tab == kSearch && m.in_field && m.stack[kSearch].size() <= 1) {
    m.query_at = 0;  // search now
    m.in_field = false;
    l.sel = 0;
    return;
  }
  const spotify_web::Page p = PageOf(l);
  if (l.sel < 0 || l.sel >= int(p.items.size())) return;
  const Item it = p.items[size_t(l.sel)];
  if (it.kind == Item::Track) {
    spotify_radio::NoteUserPaused(false);
    if (l.key == "queue") {
      soloist::Play(it.uri);
    } else {
      spotify_web::PlayFrom(l.key, l.sel);
    }
    Note(m, "Playing");
  } else if (it.kind != Item::Heading) {
    const size_t colon = it.uri.rfind(':');
    const std::string item_id = colon == std::string::npos ? "" : it.uri.substr(colon + 1);
    const char* kind = it.kind == Item::Playlist ? "playlist:" : it.kind == Item::Album ? "album:" : "artist:";
    m.stack[m.tab].push_back({std::string(kind) + item_id, it.title});
  }
}

std::string Utf8(uint32_t cp) {
  std::string s;
  if (cp < 0x80) {
    s += char(cp);
  } else if (cp < 0x800) {
    s += char(0xC0 | (cp >> 6));
    s += char(0x80 | (cp & 0x3F));
  } else if (cp < 0x10000) {
    s += char(0xE0 | (cp >> 12));
    s += char(0x80 | ((cp >> 6) & 0x3F));
    s += char(0x80 | (cp & 0x3F));
  } else {
    s += char(0xF0 | (cp >> 18));
    s += char(0x80 | ((cp >> 12) & 0x3F));
    s += char(0x80 | ((cp >> 6) & 0x3F));
    s += char(0x80 | (cp & 0x3F));
  }
  return s;
}

void PopChar(std::string& s) {
  while (!s.empty() && (s.back() & 0xC0) == 0x80) s.pop_back();
  if (!s.empty()) s.pop_back();
}

// A key pressed while the overlay is open (main thread).
void OnKey(const SDL_KeyboardEvent& k) {
  const SDL_Keycode key = k.key;
  const SDL_Keymod mod = k.mod;
  const bool cmd = mod & SDL_KMOD_GUI, ctrl = mod & SDL_KMOD_CTRL, alt = mod & SDL_KMOD_ALT;
  bool close = false;
  {
    std::lock_guard<std::mutex> l(g_mu);
    Model& m = g_m;
    const bool typing = m.tab == kSearch && m.in_field && m.stack[kSearch].size() <= 1;
    Level& lv = Cur(m);
    const spotify_web::Page page = PageOf(lv);
    auto selected = [&]() -> const Item* {
      return lv.sel >= 0 && lv.sel < int(page.items.size()) ? &page.items[size_t(lv.sel)] : nullptr;
    };
    if (key == g_hotkey && !cmd && !ctrl && !alt) {
      close = true;
    } else if (key == SDLK_ESCAPE) {
      if (m.stack[m.tab].size() > 1) Back(m);
      else if (typing && !m.query.empty()) { m.query.clear(); m.query_at = Now(); }
      else close = true;
    } else if (key == SDLK_TAB) {
      SwitchTab(m, (mod & SDL_KMOD_SHIFT) ? -1 : 1);
    } else if (key == SDLK_LEFT) {
      SwitchTab(m, -1);
    } else if (key == SDLK_RIGHT) {
      SwitchTab(m, 1);
    } else if (key == SDLK_UP) {
      Move(m, -1);
    } else if (key == SDLK_DOWN) {
      Move(m, 1);
    } else if (key == SDLK_PAGEUP) {
      Move(m, -8);
    } else if (key == SDLK_PAGEDOWN) {
      Move(m, 8);
    } else if (key == SDLK_HOME && !typing) {
      lv.sel = FirstSelectable(page, 0, 1);
    } else if (key == SDLK_END && !typing) {
      lv.sel = FirstSelectable(page, int(page.items.size()) - 1, -1);
    } else if (key == SDLK_RETURN || key == SDLK_KP_ENTER) {
      Activate(m);
    } else if (typing) {
      if (key == SDLK_BACKSPACE) {
        if (cmd) m.query.clear();
        else if (alt) {
          while (!m.query.empty() && m.query.back() == ' ') m.query.pop_back();
          while (!m.query.empty() && m.query.back() != ' ') PopChar(m.query);
        } else PopChar(m.query);
        m.query_at = Now();
      } else if (cmd && key == SDLK_V) {
        NSString* clip = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
        if (clip.length) {
          std::string t = [[clip stringByReplacingOccurrencesOfString:@"\n" withString:@" "] UTF8String];
          m.query += t.substr(0, 200);
          m.query_at = Now();
        }
      } else if (!cmd && !ctrl) {
        const SDL_Keycode ch = SDL_GetKeyFromScancode(k.scancode, mod & (SDL_KMOD_SHIFT | SDL_KMOD_CAPS), false);
        if (ch >= 0x20 && ch < 0x110000 && !(ch & SDLK_SCANCODE_MASK) && ch != 0x7F && m.query.size() < 200) {
          m.query += Utf8(uint32_t(ch));
          m.query_at = Now();
        }
      }
    } else if (key == SDLK_BACKSPACE) {
      Back(m);
    } else if (key == SDLK_SPACE) {
      const bool pause = soloist::Get().Playing();
      spotify_radio::NoteUserPaused(pause);
      pause ? soloist::Pause() : soloist::Play();
    } else if (key == SDLK_RIGHTBRACKET || key == SDLK_N) {
      spotify_radio::NoteUserPaused(false);
      soloist::Next();
    } else if (key == SDLK_LEFTBRACKET || key == SDLK_B || key == SDLK_P) {
      spotify_radio::NoteUserPaused(false);
      soloist::Prev();
    } else if (key == SDLK_S) {
      const bool on = !soloist::Get().shuffle;
      soloist::SetShuffle(on);
      Note(m, on ? "Shuffle on" : "Shuffle off");
    } else if (key == SDLK_R) {
      const std::string r = soloist::Get().repeat;
      const std::string next = r == "off" ? "context" : r == "context" ? "track" : "off";
      soloist::SetRepeat(next);
      Note(m, next == "off" ? "Repeat off" : next == "track" ? "Repeat this song" : "Repeat on");
    } else if (key == SDLK_G) {
      if (const Item* it = selected(); it && it->kind != Item::Heading && !it->uri.empty()) {
        spotify_radio::NoteUserPaused(false);
        soloist::Radio(it->uri);
        Note(m, it->kind == Item::Track ? "Song radio" : it->kind == Item::Artist ? "Artist radio"
             : it->kind == Item::Album ? "Album radio" : "Playlist radio");
      }
    } else if (key == SDLK_Q) {
      if (const Item* it = selected(); it && it->kind == Item::Track) {
        soloist::AddToQueue(it->uri);
        Note(m, "Added to queue");
      }
    } else if (key == SDLK_SLASH || (cmd && key == SDLK_F)) {
      m.tab = kSearch;
      m.stack[kSearch].resize(std::min<size_t>(m.stack[kSearch].size(), 1));
      m.in_field = true;
    }
    m.version++;
  }
  if (close) {
    SetOpen(false, 0);
    return;
  }
  LoadCurrent();
  RequestRender();
}

// ---- Input -----------------------------------------------------------------------------------------

SDL_EventFilter g_prev_filter = nullptr;
void* g_prev_data = nullptr;
// Keys (scancodes) and mouse buttons that went down while the overlay took
// them: their releases are the overlay's too (GTA's menus act on releases).
// Keys held from before it opened still get their releases.
bool g_key_ours[SDL_SCANCODE_COUNT] = {};
bool g_button_ours[8] = {};

bool SDLCALL Filter(void* /*data*/, SDL_Event* e) {
  if (g_prev_filter && !g_prev_filter(g_prev_data, e)) return false;
  const bool open = g_open.load();
  // The weapon and radio wheels' Tab and mouse (while the panel is closed).
  if (!open && wheels::OnEvent(e)) return false;
  switch (e->type) {
    case SDL_EVENT_KEY_DOWN:
      if (!open) {
        const SDL_Keymod mod = e->key.mod;
        if (e->key.key == g_hotkey && !e->key.repeat && !(mod & (SDL_KMOD_GUI | SDL_KMOD_CTRL | SDL_KMOD_ALT))) {
          @autoreleasepool {
            SetOpen(true, e->key.windowID);
          }
          if (!g_open.load()) return true;  // not drawn: the game keeps the key
          if (e->key.scancode < SDL_SCANCODE_COUNT) g_key_ours[e->key.scancode] = true;
          return false;
        }
        return true;
      }
      if (e->key.scancode < SDL_SCANCODE_COUNT) g_key_ours[e->key.scancode] = true;
      @autoreleasepool {
        OnKey(e->key);
      }
      return false;
    case SDL_EVENT_KEY_UP:
      if (e->key.scancode < SDL_SCANCODE_COUNT && g_key_ours[e->key.scancode]) {
        g_key_ours[e->key.scancode] = false;
        return false;
      }
      return true;
    case SDL_EVENT_MOUSE_BUTTON_UP:
      if (e->button.button < 8 && g_button_ours[e->button.button]) {
        g_button_ours[e->button.button] = false;
        return false;
      }
      return true;
    case SDL_EVENT_TEXT_INPUT:
    case SDL_EVENT_TEXT_EDITING:
    case SDL_EVENT_MOUSE_MOTION:
      return !open;
    case SDL_EVENT_MOUSE_BUTTON_DOWN:
      if (open && e->button.button < 8) g_button_ours[e->button.button] = true;
      return !open;
    case SDL_EVENT_MOUSE_WHEEL:
      if (!open) return true;
      {
        std::lock_guard<std::mutex> l(g_mu);
        const float y = e->wheel.direction == SDL_MOUSEWHEEL_FLIPPED ? -e->wheel.y : e->wheel.y;
        if (std::fabs(y) >= 0.5f) Move(g_m, y > 0 ? -1 : 1);
        g_m.version++;
      }
      RequestRender();
      return false;
    case SDL_EVENT_GAMEPAD_BUTTON_DOWN:
      // PS4 Touchpad click toggles the radio panel anytime (unused by GTA IV).
      if (e->gbutton.button == SDL_GAMEPAD_BUTTON_TOUCHPAD) {
        @autoreleasepool {
          SetOpen(!open, 0);
        }
        return false;
      }
      if (!open) return true;
      {
        bool close = false;
        {
          std::lock_guard<std::mutex> l(g_mu);
          Model& m = g_m;
          Level& lv = Cur(m);
          const spotify_web::Page page = PageOf(lv);
          auto selected = [&]() -> const Item* {
            return lv.sel >= 0 && lv.sel < int(page.items.size()) ? &page.items[size_t(lv.sel)] : nullptr;
          };
          switch (e->gbutton.button) {
            case SDL_GAMEPAD_BUTTON_DPAD_UP:    Move(m, -1); break;
            case SDL_GAMEPAD_BUTTON_DPAD_DOWN:  Move(m, 1); break;
            case SDL_GAMEPAD_BUTTON_DPAD_LEFT:  SwitchTab(m, -1); break;
            case SDL_GAMEPAD_BUTTON_DPAD_RIGHT: SwitchTab(m, 1); break;
            case SDL_GAMEPAD_BUTTON_SOUTH:      Activate(m); break;  // PS4 Cross
            case SDL_GAMEPAD_BUTTON_EAST:                            // PS4 Circle
              if (m.stack[m.tab].size() > 1) Back(m);
              else close = true;
              break;
            case SDL_GAMEPAD_BUTTON_WEST: {                          // PS4 Square: Play/Pause
              const bool pause = soloist::Get().Playing();
              spotify_radio::NoteUserPaused(pause);
              pause ? soloist::Pause() : soloist::Play();
              break;
            }
            case SDL_GAMEPAD_BUTTON_NORTH:                           // PS4 Triangle: Song Radio
              if (const Item* it = selected(); it && it->kind != Item::Heading && !it->uri.empty()) {
                spotify_radio::NoteUserPaused(false);
                soloist::Radio(it->uri);
                Note(m, "SONG RADIO");
              }
              break;
            case SDL_GAMEPAD_BUTTON_LEFT_SHOULDER:                   // L1: Prev
              spotify_radio::NoteUserPaused(false);
              soloist::Prev();
              break;
            case SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER:                  // R1: Next
              spotify_radio::NoteUserPaused(false);
              soloist::Next();
              break;
            default: break;
          }
          m.version++;
        }
        if (close) SetOpen(false, 0);
        else { LoadCurrent(); RequestRender(); }
      }
      return false;
    case SDL_EVENT_GAMEPAD_BUTTON_UP:
      return !open;
    default:
      return true;
  }
}

// The hotkey: the "SpotifyRadioOverlayKey" setting (an SDL key name such as
// "F7"), else `.
void LoadHotkey() {
  CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
  if (CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("SpotifyRadioOverlayKey"), kCFPreferencesCurrentApplication)) {
    if (CFGetTypeID(v) == CFStringGetTypeID()) {
      char name[64] = {};
      CFStringGetCString(CFStringRef(v), name, sizeof name, kCFStringEncodingUTF8);
      const SDL_Keycode k = SDL_GetKeyFromName(name);
      if (k != SDLK_UNKNOWN) g_hotkey = k;
    }
    CFRelease(v);
  }
}

// Waits for the game to bring SDL up, then installs the filter (SDL keeps
// one filter; any the game set stays in front of ours).
void Install() {
  std::thread([] {
    while (!(SDL_WasInit(SDL_INIT_VIDEO) & SDL_INIT_VIDEO)) std::this_thread::sleep_for(std::chrono::milliseconds(250));
    LoadHotkey();
    SDL_GetEventFilter(&g_prev_filter, &g_prev_data);
    SDL_SetEventFilter(Filter, nullptr);
    Log("overlay: press %s in the game for Spotify\n", SDL_GetKeyName(g_hotkey));
  }).detach();
}

}  // namespace

bool IsOpen() { return g_open.load(); }

// A picture of the overlay as it would show now, for tools/overlay_preview.
CGImageRef RenderPreview(int tab, const std::string& query, int sel, double w, double h, double scale) {
  Snapshot s;
  s.m.tab = tab;
  s.m.query = s.m.searched = query;
  s.m.in_field = query.empty();
  s.m.open = true;
  s.level = Cur(s.m);
  s.level.sel = sel;
  s.m.stack[tab].back().sel = sel;
  s.st = soloist::Get();
  s.page = PageOf(s.level);
  s.signed_in = spotify_web::SignedIn();
  s.signin_status = spotify_web::SignInStatus();
  s.heard = true;
  const CGRect r = PanelRect(CGSizeMake(w, h));
  return Render(s, r.size.width, r.size.height, scale);
}

}  // namespace overlay

// Starts with the game: the player (so it is signed in by the time you tune
// in), its capture, and the overlay's key.
__attribute__((constructor)) static void SpotifyRadioStart() {
  // Only in the game itself (this library is loaded by nothing else, but be
  // sure: never in a build or test tool that links it).
  if (getenv("SPOTIFY_RADIO_OFF")) return;
  spotify_radio::StartCapture();
  overlay::Install();
  wheels::Install();
}
