// iOS: the few Foundation / UIKit calls the C host layer needs (runtime/platform/ios.c, runtime/paths.c).
//
// Ported from LASRecomp v0.6.2 (runtime/platform/ios_glue.m), MIT License, Copyright (c) 2026 Peiikai. BOTWRecompMobile
// drops the randomizer's seed shortcuts; the Metal HUD quick action stays.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdatomic.h>

#include "../paths.h"
#include "../platform.h"
#include "ios_internal.h"

// ---- Home Screen quick action: "Metal HUD" sets MTL_HUD_ENABLED for this run (Metal reads it when the device is
// created, which SDL_main does later, so SDL's scene delegate is wrapped to see the launch's shortcut first).
static IMP g_sdl_will_connect;
static void will_connect(id self, SEL sel, UIScene *scene, UISceneSession *session, UISceneConnectionOptions *opts) {
    if ([opts.shortcutItem.type isEqualToString:@"metal-hud"]) setenv("MTL_HUD_ENABLED", "1", 1);
    ((void (*)(id, SEL, UIScene *, UISceneSession *, UISceneConnectionOptions *))g_sdl_will_connect)(self, sel, scene, session, opts);
}
// (SDL's own class and method: src/video/uikit/SDL_uikitappdelegate.m. A rename there must not pass as "no shortcut".)
__attribute__((constructor)) static void hook_shortcut_launch(void) {
    Class cls = objc_getClass("SDLUIKitSceneDelegate");
    Method m = class_getInstanceMethod(cls, @selector(scene:willConnectToSession:options:));
    if (!m) { fprintf(stderr, "FATAL: SDL's SDLUIKitSceneDelegate scene:willConnectToSession:options: not found\n"); abort(); }
    g_sdl_will_connect = method_setImplementation(m, (IMP)will_connect);
}

// (BOTWRecompMobile has no randomizer seed shortcuts; the start screen does not ask for play requests.)
bool plat_touch_play_request(char *seed, size_t n) { (void)seed; (void)n; return false; }
void plat_touch_shortcuts_sync(void) {}

// A tablet (iPad): the UI's phone enlargement isn't wanted on its screen.
bool plat_touch_tablet(void) { return UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad; }

// The app's Documents folder (shared through Files / Finder with UIFileSharingEnabled): the data root.
const char *plat_ios_documents(void) {
    static char path[1024];
    if (!path[0]) {
        NSString *d = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        snprintf(path, sizeof path, "%s", d.fileSystemRepresentation);
    }
    return path;
}

// The iOS version ("26.0.1"), for the log's first line.
const char *plat_ios_os_version(void) {
    static char v[32];
    if (!v[0]) snprintf(v, sizeof v, "%s", UIDevice.currentDevice.systemVersion.UTF8String);
    return v;
}

// The .app bundle's folder: shipped resources (icon, fonts, the game code when linked separately).
const char *plat_ios_bundle_dir(void) {
    static char path[1024];
    if (!path[0]) snprintf(path, sizeof path, "%s", NSBundle.mainBundle.bundlePath.fileSystemRepresentation);
    return path;
}
