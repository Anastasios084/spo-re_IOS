/*
 * sp_ios_clipboard.m -- UIPasteboard for the USER32 clipboard shims (runtime/platform/guest/src/sgp_clipboard.c);
 * the iOS counterpart of runtime/platform/macos/src/sp_clipboard.m, same mapping:
 *
 *   format 13 (CF_UNICODETEXT)  <->  public.utf8-plain-text (UTF-16 units in the game, no terminator)
 *   any other format n          <->  "org.spore-native.clipboard.cf<n>" carrying the raw bytes
 *
 * UIPasteboard has no addTypes: a clipboard of several formats is one item holding all of them, so the formats
 * put since the last clear are kept in g_item and written as that one item on each put. The change count is
 * UIPasteboard.changeCount. Only an actual read (GetClipboardData) reads the contents, so iOS shows its paste
 * notice only when the player pastes; the seq and has() queries do not read them.
 * Our own code; no game code.
 */
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <stdint.h>
#include <string.h>

long sp_mac_pb_seq(void);
int sp_mac_pb_clear(void);
int sp_mac_pb_put(uint32_t fmt, const void *p, uint32_t n);
uint32_t sp_mac_pb_get(uint32_t fmt, void *buf, uint32_t cap);
int sp_mac_pb_has(uint32_t fmt);
void sp_mac_pb_use_named(const char *name);

static UIPasteboard *named;
static NSMutableDictionary *g_item;

static UIPasteboard *pb(void) { return named ? named : UIPasteboard.generalPasteboard; }

static NSString *type_for(uint32_t fmt)
{
    if (fmt == 13) return UTTypeUTF8PlainText.identifier;
    return [NSString stringWithFormat:@"org.spore-native.clipboard.cf%u", fmt];
}

void sp_mac_pb_use_named(const char *name)
{
    @autoreleasepool {
        named = name ? [UIPasteboard pasteboardWithName:[NSString stringWithUTF8String:name] create:YES] : nil;
        g_item = nil;
    }
}

long sp_mac_pb_seq(void)
{
    @autoreleasepool { return (long)pb().changeCount; }
}

int sp_mac_pb_clear(void)
{
    @autoreleasepool {
        g_item = [NSMutableDictionary new];
        pb().items = @[];
        return 1;
    }
}

int sp_mac_pb_put(uint32_t fmt, const void *p, uint32_t n)
{
    @autoreleasepool {
        if (!g_item) g_item = [NSMutableDictionary new];
        if (fmt == 13) g_item[type_for(fmt)] = [NSString stringWithCharacters:(const unichar *)p length:n / 2];
        else g_item[type_for(fmt)] = [NSData dataWithBytes:p length:n];
        pb().items = @[ [g_item copy] ];
        return 1;
    }
}

uint32_t sp_mac_pb_get(uint32_t fmt, void *buf, uint32_t cap)
{
    @autoreleasepool {
        UIPasteboard *b = pb();
        if (fmt == 13) {
            NSString *s = b.string;
            NSUInteger units;
            if (!s) return 0;
            units = s.length;
            if (units > 0x7fffffffu / 2) units = 0x7fffffffu / 2;
            if (buf && cap) {
                NSUInteger k = cap / 2 < units ? cap / 2 : units;
                [s getCharacters:(unichar *)buf range:NSMakeRange(0, k)];
            }
            return (uint32_t)(units * 2);
        } else {
            NSData *d = [b dataForPasteboardType:type_for(fmt)];
            uint32_t n;
            if (!d) return 0;
            n = d.length > 0xffffffffu ? 0xffffffffu : (uint32_t)d.length;
            if (buf && cap) memcpy(buf, d.bytes, n < cap ? n : cap);
            return n;
        }
    }
}

int sp_mac_pb_has(uint32_t fmt)
{
    @autoreleasepool {
        UIPasteboard *b = pb();
        if (fmt == 13) return b.hasStrings ? 1 : 0;
        return [b containsPasteboardTypes:@[ type_for(fmt) ]] ? 1 : 0;
    }
}
