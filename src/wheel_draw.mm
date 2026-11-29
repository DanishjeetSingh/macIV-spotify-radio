// Draws the weapon and radio wheels with Core Graphics, in the look of
// Liberty Loadout's "Liberty" theme (Delusional94, Nexus mod 1226): separate
// near-black tiles with cut corners and a real gap between them, the tile
// under the cursor marked by an accent border and a band on its outer edge,
// a neutral bar on what you already hold, a hub with a letter-spaced category
// line over a hairline rule, and a dark wash with darker screen edges behind.
// Gold for Niko, the Lost's red for Johnny, TBoGT's magenta for Luis; the
// radio wheel is cyan in GTA IV.

#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include <cmath>
#include <map>
#include <mutex>

#include "wheel_draw.h"

namespace wheel_draw {
namespace {

struct Rgba {
  double r, g, b, a;
};

CGColorRef Color(Rgba c, double alpha = -1) {
  CGColorRef col = CGColorCreateSRGB(c.r, c.g, c.b, alpha < 0 ? c.a : alpha);
  CFAutorelease(col);
  return col;
}

Rgba Accent(const View& v) {
  switch (v.episode) {
    case 1: return {0.78, 0.13, 0.11, 1};  // The Lost MC's red
    case 2: return {0.88, 0.16, 0.56, 1};  // TBoGT's magenta
    default:
      return v.kind == kRadio ? Rgba{0.22, 0.76, 0.92, 1}   // the radio wheel's cyan
                              : Rgba{0.90, 0.66, 0.23, 1};  // Niko's gold
  }
}

const Rgba kTile{0.035, 0.037, 0.045, 0.74};
const Rgba kText{0.94, 0.94, 0.92, 1};
const Rgba kDim{0.62, 0.63, 0.64, 1};

CTFontRef Font(double size, bool bold, bool condensed = false) {
  static std::mutex mu;
  static std::map<int, CTFontRef> cache;
  const int key = int(size * 4) * 4 + bold * 2 + condensed;
  std::lock_guard<std::mutex> l(mu);
  if (auto it = cache.find(key); it != cache.end()) return it->second;
  CTFontRef f = nullptr;
  if (condensed) {
    // A condensed bold grotesque for headings, like the game's own menus.
    for (CFStringRef name : {CFSTR("HelveticaNeue-CondensedBold"), CFSTR("AvenirNextCondensed-Bold")})
      if ((f = CTFontCreateWithName(name, size, nullptr))) break;
  }
  if (!f) f = CTFontCreateUIFontForLanguage(bold ? kCTFontUIFontEmphasizedSystem : kCTFontUIFontSystem, size, nullptr);
  cache[key] = f;
  return f;
}

// Width of one line of text.
double TextWidth(const std::string& s, CTFontRef font, double kern = 0) {
  NSDictionary* attrs = @{(id)kCTFontAttributeName : (__bridge id)font, (id)kCTKernAttributeName : @(kern)};
  NSAttributedString* as = [[NSAttributedString alloc] initWithString:@(s.c_str()) attributes:attrs];
  CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)as);
  const double w = CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
  CFRelease(line);
  return w;
}

// One line of text centred on x with its baseline at y (y grows upwards),
// cut with "…" past max_w.
void TextCentred(CGContextRef c, std::string s, double x, double y, CTFontRef font, CGColorRef color,
                 double max_w, double kern = 0) {
  if (s.empty()) return;
  NSString* ns = @(s.c_str());
  if (!ns) return;
  NSDictionary* attrs = @{(id)kCTFontAttributeName : (__bridge id)font,
                          (id)kCTForegroundColorAttributeName : (__bridge id)color,
                          (id)kCTKernAttributeName : @(kern)};
  NSAttributedString* as = [[NSAttributedString alloc] initWithString:ns attributes:attrs];
  CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)as);
  double w = CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
  if (w > max_w) {
    NSAttributedString* dots = [[NSAttributedString alloc] initWithString:@"…" attributes:attrs];
    CTLineRef tok = CTLineCreateWithAttributedString((CFAttributedStringRef)dots);
    CTLineRef cut = CTLineCreateTruncatedLine(line, max_w, kCTLineTruncationEnd, tok);
    CFRelease(tok);
    if (cut) {
      CFRelease(line);
      line = cut;
      w = CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
    }
  }
  CGContextSetTextMatrix(c, CGAffineTransformIdentity);
  CGContextSetTextPosition(c, x - w / 2, y);
  CTLineDraw(line, c);
  CFRelease(line);
}

std::string Upper(const std::string& s) {
  NSString* ns = @(s.c_str());
  return ns ? std::string(ns.uppercaseString.UTF8String) : s;
}

// Icons: PNGs taken from the game's own textures, loaded once.
CGImageRef Icon(const std::string& name) {
  static std::mutex mu;
  static std::map<std::string, CGImageRef> cache;
  if (name.empty()) return nullptr;
  std::lock_guard<std::mutex> l(mu);
  if (auto it = cache.find(name); it != cache.end()) return it->second;
  CGImageRef img = nullptr;
  NSURL* url = [NSURL fileURLWithPath:@((IconDir() + "/" + name + ".png").c_str())];
  if (CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, nullptr)) {
    img = CGImageSourceCreateImageAtIndex(src, 0, nullptr);
    CFRelease(src);
  }
  cache[name] = img;  // null too: not looked for again
  return img;
}

// The opaque part of an icon (the game's are drawn in the middle of a wider
// texture), so it can be fitted to its tile.
CGRect OpaqueBounds(CGImageRef img) {
  static std::mutex mu;
  static std::map<CGImageRef, CGRect> cache;
  std::lock_guard<std::mutex> l(mu);
  if (auto it = cache.find(img); it != cache.end()) return it->second;
  const size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
  CGRect r = CGRectMake(0, 0, w, h);
  std::vector<uint8_t> px(w * h * 4);
  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  CGContextRef c = CGBitmapContextCreate(px.data(), w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
  CGColorSpaceRelease(cs);
  if (c) {
    CGContextDrawImage(c, CGRectMake(0, 0, w, h), img);
    CGContextRelease(c);
    size_t x0 = w, y0 = h, x1 = 0, y1 = 0;
    for (size_t y = 0; y < h; y++)
      for (size_t x = 0; x < w; x++)
        if (px[(y * w + x) * 4 + 3] > 24) {
          x0 = std::min(x0, x), x1 = std::max(x1, x);
          y0 = std::min(y0, y), y1 = std::max(y1, y);
        }
    // Bitmap rows run top-down; images are drawn bottom-up.
    if (x1 >= x0 && y1 >= y0) r = CGRectMake(x0, h - 1 - y1, x1 - x0 + 1, y1 - y0 + 1);
  }
  cache[img] = r;
  return r;
}

// Draws `img`'s opaque part fitted into `box`, centred.
void DrawIcon(CGContextRef c, CGImageRef img, CGRect box, double alpha) {
  const CGRect ob = OpaqueBounds(img);
  const double k = std::min(box.size.width / ob.size.width, box.size.height / ob.size.height);
  const double fw = CGImageGetWidth(img) * k, fh = CGImageGetHeight(img) * k;
  const double ox = CGRectGetMidX(box) - (ob.origin.x + ob.size.width / 2) * k;
  const double oy = CGRectGetMidY(box) - (ob.origin.y + ob.size.height / 2) * k;
  CGContextSaveGState(c);
  CGContextSetAlpha(c, alpha);
  CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
  CGContextDrawImage(c, CGRectMake(ox, oy, fw, fh), img);
  CGContextRestoreGState(c);
}

CGPoint Polar(CGPoint o, double r, double a) { return CGPointMake(o.x + r * std::cos(a), o.y + r * std::sin(a)); }

// A tile: the ring between radii r0 and r1, angles a0 > a1 (clockwise from
// a0 to a1, in radians, y up), with a gap of `gap` points on each side and
// corners cut by `cut` points.
CGPathRef TilePath(CGPoint o, double r0, double r1, double a0, double a1, double gap, double cut) {
  // The gap is a constant width, so it is a larger angle on the inner edge.
  const double g0 = gap / 2 / r0, g1 = gap / 2 / r1;
  const double c0 = cut / r0, c1 = cut / r1;
  const double s0 = a0 - g0, e0 = a1 + g0;  // inner edge, from start to end
  const double s1 = a0 - g1, e1 = a1 + g1;  // outer edge
  CGMutablePathRef p = CGPathCreateMutable();
  // Outer edge, clockwise, with its two corners cut.
  CGPathMoveToPoint(p, nullptr, Polar(o, r1 - cut, s1).x, Polar(o, r1 - cut, s1).y);
  CGPathAddLineToPoint(p, nullptr, Polar(o, r1, s1 - c1).x, Polar(o, r1, s1 - c1).y);
  CGPathAddArc(p, nullptr, o.x, o.y, r1, s1 - c1, e1 + c1, true);
  CGPathAddLineToPoint(p, nullptr, Polar(o, r1 - cut, e1).x, Polar(o, r1 - cut, e1).y);
  // Inner edge, back, corners cut.
  CGPathAddLineToPoint(p, nullptr, Polar(o, r0 + cut, e0).x, Polar(o, r0 + cut, e0).y);
  CGPathAddLineToPoint(p, nullptr, Polar(o, r0, e0 + c0).x, Polar(o, r0, e0 + c0).y);
  CGPathAddArc(p, nullptr, o.x, o.y, r0, e0 + c0, s0 - c0, false);
  CGPathAddLineToPoint(p, nullptr, Polar(o, r0 + cut, s0).x, Polar(o, r0 + cut, s0).y);
  CGPathCloseSubpath(p);
  return p;
}

// An arc band inside a tile along radius r, `width` thick.
void Band(CGContextRef c, CGPoint o, double r, double width, double a0, double a1, double gap, CGColorRef col) {
  const double g = (gap / 2 + 4) / r;
  CGContextSaveGState(c);
  CGContextSetStrokeColorWithColor(c, col);
  CGContextSetLineWidth(c, width);
  CGContextSetLineCap(c, kCGLineCapButt);
  CGContextAddArc(c, o.x, o.y, r, a0 - g, a1 + g, true);
  CGContextStrokePath(c);
  CGContextRestoreGState(c);
}

// A small power symbol for the radio's OFF wedge.
void PowerGlyph(CGContextRef c, CGPoint p, double s, CGColorRef col) {
  CGContextSaveGState(c);
  CGContextSetStrokeColorWithColor(c, col);
  CGContextSetLineWidth(c, std::max(2.0, s * 0.13));
  CGContextSetLineCap(c, kCGLineCapRound);
  CGContextAddArc(c, p.x, p.y, s * 0.42, M_PI / 2 - 0.62, M_PI / 2 + 0.62 - 2 * M_PI, true);
  CGContextStrokePath(c);
  CGContextMoveToPoint(c, p.x, p.y + s * 0.05);
  CGContextAddLineToPoint(c, p.x, p.y + s * 0.55);
  CGContextStrokePath(c);
  CGContextRestoreGState(c);
}

}  // namespace

std::string IconDir() {
  return std::string(NSHomeDirectory().UTF8String) + "/Library/Application Support/macIV-spotify-radio/icons";
}

CGImageRef Render(const View& v, double w, double h, double scale) {
  const size_t pw = size_t(std::lround(w * scale)), ph = size_t(std::lround(h * scale));
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef c = CGBitmapContextCreate(nullptr, pw, ph, 8, 0, cs, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
  CGColorSpaceRelease(cs);
  if (!c) return nullptr;
  CGContextScaleCTM(c, scale, scale);
  CGContextSetShouldSmoothFonts(c, false);

  const Rgba accent = Accent(v);
  const CGPoint o = CGPointMake(w / 2, h / 2);

  // The wash: near-black over everything, darker toward the edges.
  CGContextSetFillColorWithColor(c, Color({0.0, 0.0, 0.01, 0.34}));
  CGContextFillRect(c, CGRectMake(0, 0, w, h));
  {
    const CGFloat comps[] = {0, 0, 0, 0, 0, 0, 0, 0.55};
    const CGFloat locs[] = {0.35, 1};
    CGColorSpaceRef gcs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGGradientRef g = CGGradientCreateWithColorComponents(gcs, comps, locs, 2);
    CGContextDrawRadialGradient(c, g, o, 0, o, std::hypot(w, h) / 2, kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
    CGColorSpaceRelease(gcs);
  }

  const int n = int(v.slices.size());
  if (n == 0) {
    CGImageRef img = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    return img;
  }
  const double R = std::min(std::min(w, h) * 0.40, 400.0);  // outer radius
  const double r = R * 0.50;                                  // inner radius
  const double gap = std::max(5.0, R * 0.022), cut = R * 0.035;
  const double span = 2 * M_PI / n;

  for (int i = 0; i < n; i++) {
    const Slice& s = v.slices[size_t(i)];
    const double mid = M_PI / 2 - i * span;  // clockwise from the top
    const double a0 = mid + span / 2, a1 = mid - span / 2;
    const bool hov = i == v.hovered, held = i == v.held;
    CGPathRef path = TilePath(o, r, R, a0, a1, gap, cut);

    CGContextAddPath(c, path);
    CGContextSetFillColorWithColor(c, Color(kTile, s.empty ? 0.42 : (hov ? 0.86 : kTile.a)));
    CGContextFillPath(c);
    if (hov) {
      // The cursor's tile: an accent border and a band riding its outer edge.
      CGContextAddPath(c, path);
      CGContextSetStrokeColorWithColor(c, Color(accent, 0.95));
      CGContextSetLineWidth(c, 2);
      CGContextStrokePath(c);
      Band(c, o, R - 5, 6, a0, a1, gap, Color(accent, 1));
    } else {
      CGContextAddPath(c, path);
      CGContextSetStrokeColorWithColor(c, Color({1, 1, 1, 1}, 0.07));
      CGContextSetLineWidth(c, 1);
      CGContextStrokePath(c);
    }
    if (held) Band(c, o, r + 4, 3, a0, a1, gap, Color({0.80, 0.81, 0.82, 1}, 0.75));  // what you hold
    CGPathRelease(path);

    // The icon (or a name) in the middle of the tile, the ammo under it.
    const double rm = (r + R) / 2;
    const CGPoint p = Polar(o, rm, mid);
    const double chord = 2 * rm * std::sin(span / 2) - gap;
    const double bw = std::min(chord * 0.80, (R - r) * 1.05), bh = (R - r) * 0.42;
    const double icon_alpha = s.empty ? 0.0 : (hov ? 1.0 : 0.82);
    const double lift = s.ammo.empty() ? 0 : bh * 0.18;
    if (CGImageRef img = Icon(s.icon); img && !s.empty) {
      DrawIcon(c, img, CGRectMake(p.x - bw / 2, p.y - bh / 2 + lift, bw, bh), icon_alpha);
    } else if (s.icon == "radio_off") {
      PowerGlyph(c, CGPointMake(p.x, p.y - bh * 0.15), bh * 0.62, Color(hov ? kText : kDim));
    } else if (!s.empty) {
      TextCentred(c, Upper(s.label), p.x, p.y - 5 + lift, Font(std::max(12.0, R * 0.040), true, true),
                  Color(hov ? kText : kDim), chord * 0.86, 0.8);
    }
    if (!s.ammo.empty() && !s.empty)
      TextCentred(c, s.ammo, p.x, p.y - bh / 2 - std::max(11.0, R * 0.032) + lift * 0.4,
                  Font(std::max(11.0, R * 0.031), true), Color(hov ? kText : kDim, hov ? 1 : 0.85), chord * 0.9);
  }

  // The hub: category (letter-spaced) over a hairline rule, then the name.
  const double hr = r - gap * 1.6;
  CGContextSetFillColorWithColor(c, Color(kTile, 0.80));
  CGContextFillEllipseInRect(c, CGRectMake(o.x - hr, o.y - hr, hr * 2, hr * 2));
  CGContextSetStrokeColorWithColor(c, Color({1, 1, 1, 1}, 0.08));
  CGContextSetLineWidth(c, 1);
  CGContextStrokeEllipseInRect(c, CGRectMake(o.x - hr, o.y - hr, hr * 2, hr * 2));

  const int show = v.hovered >= 0 && v.hovered < n ? v.hovered : v.held;
  const double text_w = hr * 1.62;
  if (show >= 0 && show < n) {
    const Slice& s = v.slices[size_t(show)];
    std::string group = v.kind == kRadio ? (show == 0 ? "RADIO" : "STATION") : Upper(s.group);
    const double gsize = std::max(10.0, R * 0.029), nsize = std::max(16.0, R * 0.066);
    TextCentred(c, group, o.x, o.y + nsize * 0.62 + gsize * 0.6, Font(gsize, true), Color(accent), text_w, gsize * 0.32);
    CGContextSetFillColorWithColor(c, Color({1, 1, 1, 1}, 0.28));
    const double rule = std::min(text_w * 0.62, std::max(40.0, TextWidth(group, Font(gsize, true), gsize * 0.32) * 1.5));
    CGContextFillRect(c, CGRectMake(o.x - rule / 2, o.y + nsize * 0.62, rule, 1));
    const std::string name = s.empty ? std::string("Empty") : s.label;
    TextCentred(c, Upper(name), o.x, o.y - nsize * 0.40, Font(nsize, true, true), Color(s.empty ? kDim : kText), text_w, 0.5);
    std::string sub = v.kind == kRadio ? (show == v.held ? v.now_playing : "") : (s.empty ? "" : s.ammo);
    if (!sub.empty())
      TextCentred(c, sub, o.x, o.y - nsize * 0.40 - gsize * 2.1, Font(gsize * 1.15, false), Color(kDim), text_w);
  }
  if (v.pages > 1) {
    // Page dots under the hub text.
    const double d = std::max(5.0, R * 0.014), step = d * 2.4;
    const double x0 = o.x - step * (v.pages - 1) / 2, y = o.y - hr * 0.70;
    for (int i = 0; i < v.pages; i++) {
      CGContextSetFillColorWithColor(c, i == v.page ? Color(accent) : Color({1, 1, 1, 1}, 0.30));
      CGContextFillEllipseInRect(c, CGRectMake(x0 + i * step - d / 2, y - d / 2, d, d));
    }
  }

  CGImageRef img = CGBitmapContextCreateImage(c);
  CGContextRelease(c);
  return img;
}

}  // namespace wheel_draw
