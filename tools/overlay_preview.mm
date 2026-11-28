// Saves pictures of the overlay with live data (no game needed):
//   tools/overlay_preview <out-dir>
// Build: tools/build_test.sh preview
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <string>

#include "soloist.h"
#include "spotify_web.h"

namespace overlay {
CGImageRef RenderPreview(int tab, const std::string& query, int sel, double w, double h, double scale);
}

static void Spin(double s) { [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:s]]; }

static void Save(CGImageRef img, NSString* path) {
  CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                                                            (__bridge CFStringRef)UTTypePNG.identifier, 1, nullptr);
  CGImageDestinationAddImage(d, img, nullptr);
  CGImageDestinationFinalize(d);
  CFRelease(d);
  CGImageRelease(img);
  printf("saved %s\n", path.UTF8String);
}

int main(int argc, char** argv) {
  @autoreleasepool {
    NSString* out = argc > 1 ? @(argv[1]) : @".";
    soloist::Start();
    for (int i = 0; i < 100 && !(soloist::Get().logged_in && !soloist::Get().status.empty()); i++) Spin(0.1);
    const char* keys[] = {"liked", "playlists", "recent", "search:daft punk"};
    for (const char* k : keys) spotify_web::Request(k);
    // Twice: the first pass asks for the covers, the second draws them.
    for (int pass = 0; pass < 2; pass++) {
      Spin(4);
      overlay::RenderPreview(1, "", 2, 1440, 900, 2);
      overlay::RenderPreview(0, "daft punk", 1, 1440, 900, 2);
      overlay::RenderPreview(2, "", 0, 1440, 900, 2);
    }
    Spin(3);
    for (const char* k : keys) {
      const spotify_web::Page p = spotify_web::Get(k);
      printf("%s: %zu items, loading %d, version %llu, error '%s'\n", k, p.items.size(), p.loading,
             (unsigned long long)p.version, p.error.c_str());
    }
    Save(overlay::RenderPreview(1, "", 2, 1440, 900, 2), [out stringByAppendingPathComponent:@"overlay-liked.png"]);
    Save(overlay::RenderPreview(0, "daft punk", 1, 1440, 900, 2), [out stringByAppendingPathComponent:@"overlay-search.png"]);
    Save(overlay::RenderPreview(2, "", 0, 1440, 900, 2), [out stringByAppendingPathComponent:@"overlay-playlists.png"]);
  }
  return 0;
}
