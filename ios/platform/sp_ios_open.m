/* sp_ios_open.m -- open a web link in the user's browser (the iOS counterpart of
 * runtime/platform/macos/src/sp_open.m). The HLE's ShellExecuteW (runtime/hle/src/shell_stub.c) filters the
 * game's call and finds sp_mac_open_url with dlsym; the same checks are repeated here, so only an http(s)
 * URL with a host reaches UIApplication from this entry point. The open is asynchronous on iOS: success means
 * the URL was handed to the system. Our own code; no game code. */
#import <UIKit/UIKit.h>

#include "sp_macos.h"

static NSURL *checked(const char *utf8)
{
    if (!utf8 || !*utf8) return nil;
    NSString *s = [NSString stringWithUTF8String:utf8];
    NSURL *u = s ? [NSURL URLWithString:s] : nil;
    NSString *scheme = u.scheme.lowercaseString;
    if (!u || !([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) || u.host.length == 0) return nil;
    return u;
}

int sp_mac_open_url_check(const char *utf8)
{
    @autoreleasepool { return checked(utf8) != nil; }
}

int sp_mac_open_url(const char *utf8)
{
    @autoreleasepool {
        NSURL *u = checked(utf8);
        if (!u) return 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            [UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil];
        });
        return 1;
    }
}
