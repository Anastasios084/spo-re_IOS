// SporeProbe: can this device give the translated game its 4 GiB guest window?
// Reserves 4 GiB + 64 KiB (PROT_NONE, MAP_NORESERVE) as runtime/core does, then commits and touches
// 256 MiB steps up to 2.5 GiB, reporting how far it got. Results go to the screen and to os_log.
#import <UIKit/UIKit.h>
#import <os/log.h>
#import <Metal/Metal.h>
#include <mach/mach.h>
#include <os/proc.h>
#include <sys/mman.h>
#include <string.h>

static NSString *progress_path;
static void note(NSMutableString *r) {
    [r writeToFile:progress_path atomically:NO encoding:NSUTF8StringEncoding error:nil];
}
static NSString *probe(void) {
    NSMutableString *r = [NSMutableString string];
    progress_path = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES)[0]
        stringByAppendingPathComponent:@"progress.txt"];
    size_t win = 0x100000000ull + 0x10000ull;
    [r appendFormat:@"os_proc_available_memory: %zu MiB\n", os_proc_available_memory() >> 20];
    {
        id<MTLDevice> d = MTLCreateSystemDefaultDevice();
        [r appendFormat:@"Metal %@: BC %d, apple9 %d, apple10 %d, maxBuffer %lu MiB, workingSet %llu MiB\n", d.name,
            (int)d.supportsBCTextureCompression, (int)[d supportsFamily:MTLGPUFamilyApple9], (int)[d supportsFamily:MTLGPUFamilyApple10],
            (unsigned long)(d.maxBufferLength >> 20), (unsigned long long)(d.recommendedMaxWorkingSetSize >> 20)];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBC3_RGBA width:256 height:256 mipmapped:NO];
        id<MTLTexture> t = [d newTextureWithDescriptor:td];
        [r appendFormat:@"BC3 texture create: %s\n", t ? "ok" : "nil"];
    }
    note(r);
    void *p = mmap(NULL, win, PROT_NONE, MAP_ANON | MAP_PRIVATE | MAP_NORESERVE, -1, 0);
    if (p == MAP_FAILED) {
        [r appendFormat:@"RESERVE 4 GiB: FAILED (%s)\n", strerror(errno)];
        for (size_t gb = 3; gb >= 1; gb--) {
            void *q = mmap(NULL, gb << 30, PROT_NONE, MAP_ANON | MAP_PRIVATE | MAP_NORESERVE, -1, 0);
            [r appendFormat:@"reserve %zu GiB: %s\n", gb, q == MAP_FAILED ? "failed" : "ok"];
            if (q != MAP_FAILED) { munmap(q, gb << 30); break; }
        }
        return r;
    }
    [r appendFormat:@"RESERVE 4 GiB: ok at %p\n", p];
    note(r);
    // a fixed mapping inside the window, as the image loader does for the embedded image
    void *img = mmap((char *)p + 0x400000, 0x2000000, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_ANON | MAP_PRIVATE, -1, 0);
    [r appendFormat:@"MAP_FIXED inside: %s\n", img == MAP_FAILED ? "failed" : "ok"];
    size_t step = 256ull << 20, done = 0;
    for (size_t off = 0x10000000ull; off + step <= 0x10000000ull + (2560ull << 20); off += step) {
        if (mprotect((char *)p + off, step, PROT_READ | PROT_WRITE)) {
            [r appendFormat:@"commit at +%zu MiB failed (%s)\n", done >> 20, strerror(errno)];
            break;
        }
        memset((char *)p + off, 0x5a, step);
        done += step;
        [r appendFormat:@"touched %zu MiB (available %zu MiB)\n", done >> 20, os_proc_available_memory() >> 20];
        note(r);
        os_log(OS_LOG_DEFAULT, "SporeProbe touched %zu MiB, available %zu MiB", done >> 20, os_proc_available_memory() >> 20);
    }
    [r appendFormat:@"TOUCHED: %zu MiB, available now %zu MiB\n", done >> 20, os_proc_available_memory() >> 20];
    return r;
}

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation AppDelegate
- (UISceneConfiguration *)application:(UIApplication *)app configurationForConnectingSceneSession:(UISceneSession *)session
                               options:(UISceneConnectionOptions *)options {
    UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:@"Default" sessionRole:session.role];
    c.delegateClass = NSClassFromString(@"SceneDelegate");
    return c;
}
@end

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
@implementation SceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)opts {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    UIViewController *vc = [UIViewController new];
    UITextView *tv = [[UITextView alloc] initWithFrame:vc.view.bounds];
    tv.font = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightRegular];
    tv.editable = NO;
    tv.text = @"probing...";
    [vc.view addSubview:tv];
    self.window.rootViewController = vc;
    [self.window makeKeyAndVisible];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *s = probe();
        os_log(OS_LOG_DEFAULT, "SporeProbe RESULT %{public}@", s);
        NSString *path = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES)[0]
            stringByAppendingPathComponent:@"probe.txt"];
        [s writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{ tv.text = s; });
    });
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
