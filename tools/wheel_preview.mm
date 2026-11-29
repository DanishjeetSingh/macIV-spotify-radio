// Saves pictures of the weapon and radio wheels (no game needed):
//   tools/wheel_preview <out-dir> [background.png]
// Build: tools/build_test.sh wheels
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include "wheel_draw.h"

using namespace wheel_draw;

static CGImageRef Load(const char* path) {
  CGImageRef img = nullptr;
  if (CGImageSourceRef s = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(path)], nullptr)) {
    img = CGImageSourceCreateImageAtIndex(s, 0, nullptr);
    CFRelease(s);
  }
  return img;
}

static void Save(const View& v, CGImageRef bg, NSString* path) {
  const double w = 1440, h = 900, scale = 2;
  CGImageRef wheel = Render(v, w, h, scale);
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef c = CGBitmapContextCreate(nullptr, size_t(w * scale), size_t(h * scale), 8, 0, cs,
                                         kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
  CGColorSpaceRelease(cs);
  const CGRect all = CGRectMake(0, 0, w * scale, h * scale);
  if (bg) {
    CGContextDrawImage(c, all, bg);
  } else {
    CGContextSetRGBFillColor(c, 0.42, 0.47, 0.52, 1);
    CGContextFillRect(c, all);
  }
  CGContextDrawImage(c, all, wheel);
  CGImageRef out = CGBitmapContextCreateImage(c);
  CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                                                            (__bridge CFStringRef)UTTypePNG.identifier, 1, nullptr);
  CGImageDestinationAddImage(d, out, nullptr);
  CGImageDestinationFinalize(d);
  CFRelease(d);
  CGImageRelease(out);
  CGImageRelease(wheel);
  CGContextRelease(c);
  printf("saved %s\n", path.UTF8String);
}

int main(int argc, char** argv) {
  @autoreleasepool {
    NSString* out = argc > 1 ? @(argv[1]) : @".";
    CGImageRef bg = argc > 2 ? Load(argv[2]) : nullptr;

    View wv;
    wv.kind = kWeapons;
    wv.slices = {
        {"Unarmed", "Unarmed", "fist_icon", ""},
        {"Baseball Bat", "Melee", "w_bat", ""},
        {"Combat Pistol", "Handgun", "w_eagle", "45 / 9"},
        {"Pump Shotgun", "Shotgun", "w_shotgun", "", true},
        {"SMG", "SMG", "w_mp5", "240 / 30"},
        {"Assault Rifle", "Rifle", "w_ak47", "210 / 30"},
        {"Sniper Rifle", "Sniper", "w_rifle", "", true},
        {"RPG", "Heavy", "rpg", "4 / 1"},
        {"Grenades", "Thrown", "w_grenade", "8"},
    };
    wv.hovered = 5;
    wv.held = 2;
    Save(wv, bg, [out stringByAppendingPathComponent:@"wheel-weapons.png"]);

    View rv;
    rv.kind = kRadio;
    const char* st[][2] = {{"Radio Off", "radio_off"}, {"The Vibe 98.8", "thevibe_col"}, {"Liberty Rock Radio", "lrr_col"},
                           {"Journey", "thejourney_col"}, {"Massive B Soundsystem", "massiveb_col"},
                           {"K109 The Studio", "k109_col"}, {"WKTT Radio", "wktt_col"}, {"Liberty City Hardcore", "lchc_col"},
                           {"The Beat 102.7", "beat_col"}, {"Radio Broker", "radiobroker_col"},
                           {"Vladivostok FM", "vladivostok_col"}, {"Independence FM", "independence_col"},
                           {"Fusion FM", "fusion_col"}};
    for (auto& s : st) rv.slices.push_back({s[0], "", s[1], ""});
    rv.hovered = 11;
    rv.held = 11;
    rv.page = 0;
    rv.pages = 2;
    rv.now_playing = "Daft Punk - Digital Love";
    Save(rv, bg, [out stringByAppendingPathComponent:@"wheel-radio.png"]);
  }
  return 0;
}
