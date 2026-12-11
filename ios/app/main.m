/*
 * main.m -- the iOS app around Spore Native (spo-re's runtime and translated game, built by ios/tools/build_ios.py).
 *
 * UIKit starts as any app (scene lifecycle, required on iOS 27). Once the scene is first active, the runtime's
 * main (runtime/image/src/main.c, compiled as sg_runtime_main) runs on the main thread, as on macOS, from a run-loop
 * timer; the platform layer (ios/platform/sp_ios_window.m) pumps UIKit's events from the game's PeekMessage. It
 * runs on a 64 MiB stack of its own (stack_switch.s), as iOS gives the main thread only 1 MiB.
 *
 * Game files: the player copies their Spore folder (the one holding SporebinEP1, DataEP1, Data ...) into the app's
 * Documents (Finder's iPhone Files tab, or the Files app: On My iPhone > Spore Native). The first folder in Documents
 * with SporebinEP1/SporeApp.exe in it is used. Logs go to Documents/Logs. Documents/spore-env.txt (KEY=VALUE lines,
 * optional) sets runtime options (docs/README: SPORE_*).
 * Our own code; no game code.
 */
#import <UIKit/UIKit.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

int sg_runtime_main(int argc, char **argv);
void sp_ios_scene_connect(void *window_scene);
void sp_ios_scene_active(int active);
void sp_ios_scene_background(int bg);
UIView *sp_ios_game_view(void);
void sp_ios_call_on_stack(void *stack_top, void (*fn)(void *), void *arg);
void sp_ios_relayout(void);
int sp_ios_default_mode(uint32_t *w, uint32_t *h);

#define GAME_STACK (64u << 20)

static int g_started;
static NSString *g_game_dir;

static NSString *documents(void)
{
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

/* A child of dir whose name matches `name` case-insensitively (copies from Windows keep any case). */
static NSString *child_ci(NSString *dir, NSString *name)
{
    for (NSString *f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil])
        if ([f caseInsensitiveCompare:name] == NSOrderedSame) return [dir stringByAppendingPathComponent:f];
    return nil;
}

static NSString *exe_in(NSString *game)
{
    NSString *bin = child_ci(game, @"SporebinEP1");
    return bin ? child_ci(bin, @"SporeApp.exe") : nil;
}

static NSString *find_game(void)
{
    NSString *docs = documents();
    if (exe_in(docs)) return docs;
    for (NSString *f in [[NSFileManager.defaultManager contentsOfDirectoryAtPath:docs error:nil]
             sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *p = [docs stringByAppendingPathComponent:f];
        if (exe_in(p)) return p;
    }
    return nil;
}

static void set_default(const char *k, NSString *v)
{
    const char *e = getenv(k);
    if (!e || !*e) setenv(k, v.fileSystemRepresentation, 1);
}

static void read_env_file(NSString *path)
{
    NSString *s = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    for (NSString *line in [s componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *l = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!l.length || [l hasPrefix:@"#"]) continue;
        NSRange eq = [l rangeOfString:@"="];
        if (eq.location == NSNotFound || eq.location == 0) continue;
        NSString *k = [l substringToIndex:eq.location], *v = [l substringFromIndex:eq.location + 1];
        setenv(k.UTF8String, v.UTF8String, 1);
    }
}

static void open_log(void)
{
    NSString *dir = [documents() stringByAppendingPathComponent:@"Logs"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    char name[64];
    time_t t = time(NULL);
    strftime(name, sizeof name, "%Y-%m-%d %H-%M-%S.log", localtime(&t));
    NSString *p = [dir stringByAppendingPathComponent:@(name)];
    int fd = open(p.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    dup2(fd, 1);
    dup2(fd, 2);
    close(fd);
    setvbuf(stdout, NULL, _IOLBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
    /* keep the newest 20 logs */
    NSArray *logs = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]
        sortedArrayUsingSelector:@selector(compare:)];
    for (NSUInteger i = 0; i + 20 < logs.count; i++)
        [NSFileManager.defaultManager removeItemAtPath:[dir stringByAppendingPathComponent:logs[i]] error:nil];
}

/* The game's display options (AppData/Spore/Preferences/Preferences.prop, "Key Value" lines): fullscreen at the
 * Settings app's Interface Size, so the game fills the screen from its first start, and edge scrolling off on the
 * first setup (a touch leaves the cursor where the finger lifted, and an edge tap would scroll the camera for good).
 * The player's later choices in the game's options (any resolution in its list) stay: the file is only touched
 * again when the Interface Size or the screen changes. */
static void set_pref(NSMutableArray<NSString *> *lines, NSString *key, NSString *value)
{
    NSString *line = [NSString stringWithFormat:@"%@ %@", key, value];
    for (NSUInteger i = 0; i < lines.count; i++)
        if ([lines[i] hasPrefix:[key stringByAppendingString:@" "]]) { lines[i] = line; return; }
    [lines addObject:line];
}

static void setup_display_prefs(NSString *sup)
{
    uint32_t w = 0, h = 0;
    int idx = sp_ios_default_mode(&w, &h);
    if (idx < 0 || !w || !h) return;
    NSString *dir = [sup stringByAppendingPathComponent:@"AppData/Spore/Preferences"];
    NSString *path = [dir stringByAppendingPathComponent:@"Preferences.prop"];
    NSString *marker = [sup stringByAppendingPathComponent:@"ios-display-mode.txt"];
    NSString *want = [NSString stringWithFormat:@"%ux%u mode %d", w, h, idx];
    NSString *had = [NSString stringWithContentsOfFile:marker encoding:NSUTF8StringEncoding error:nil];
    if ([had isEqualToString:want]) return;
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    NSMutableArray<NSString *> *lines = [NSMutableArray new];
    for (NSString *l in [text componentsSeparatedByString:@"\n"]) {
        NSString *t = [l stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (t.length) [lines addObject:t];
    }
    if (!text) set_pref(lines, @"OptionVersion", @"9");   /* the version this exe writes; an older one resets */
    set_pref(lines, @"OptionScreenSize", [NSString stringWithFormat:@"%d", idx]);
    set_pref(lines, @"OptionFullScreen", @"1");
    if (!had) set_pref(lines, @"OptionEdgeScroll", @"0");
    NSString *out = [[lines componentsJoinedByString:@"\r\n"] stringByAppendingString:@"\r\n"];
    if ([out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil])
        [want writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:nil];
    fprintf(stderr, "spore-ios: display preferences: %ux%u fullscreen (mode %d)%s, in %s\n", w, h, idx,
            had ? "" : ", edge scrolling off", path.fileSystemRepresentation);
}

static int g_rc;
static void run_runtime(void *unused)
{
    (void)unused;
    static char *argv[] = {"spore", "--run", NULL};
    g_rc = sg_runtime_main(2, argv);
}

static void start_game(void)
{
    open_log();
    NSString *docs = documents();
    NSString *lib = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    NSString *sup = [lib stringByAppendingPathComponent:@"Application Support/Spore Native"];
    NSString *caches = [lib stringByAppendingPathComponent:@"Caches"];
    [NSFileManager.defaultManager createDirectoryAtPath:sup withIntermediateDirectories:YES attributes:nil error:nil];
    read_env_file([docs stringByAppendingPathComponent:@"spore-env.txt"]);
    set_default("SPORE_GAME_DIR", g_game_dir);
    set_default("SPORE_EXE", exe_in(g_game_dir));
    set_default("SPORE_DOCUMENTS_DIR", docs);            /* "My Spore Creations" shows in the Files app */
    set_default("SPORE_SUPPORT_DIR", sup);
    set_default("SPORE_D3D9MSL_CACHE", [caches stringByAppendingPathComponent:@"shadercache"]);
    set_default("SPORE_REPO_ROOT", caches);
    set_default("SPORE_MISS_LOG", [docs stringByAppendingPathComponent:@"Logs/dispatch-misses.txt"]);
    /* the renderer's frame floor follows the panel (120 Hz ProMotion), not its 60 Hz default */
    set_default("SPORE_D3D9_FPS", [NSString stringWithFormat:@"%ld", (long)UIScreen.mainScreen.maximumFramesPerSecond]);
    /* Sharpness (the Settings app): the renderer's render scale. Auto draws the game's resolution at the whole
     * multiple nearest to the screen's pixels, so a large interface (a low resolution) stays sharp. */
    NSString *sharp = [NSUserDefaults.standardUserDefaults stringForKey:@"sharpness"] ?: @"auto";
    set_default("SPORE_RENDER_SCALE", [@[@"auto", @"1", @"2", @"3"] containsObject:sharp] ? sharp : @"auto");
    setup_display_prefs(sup);
    chdir(sup.fileSystemRepresentation);
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    fprintf(stderr, "spore-ios: Spore Native %s (%s) on %s %s, %s\n",
            [info[@"CFBundleShortVersionString"] UTF8String], [info[@"CFBundleVersion"] UTF8String],
            UIDevice.currentDevice.systemName.UTF8String, UIDevice.currentDevice.systemVersion.UTF8String,
            UIDevice.currentDevice.model.UTF8String);
    static const char *shown[] = {"SPORE_GAME_DIR", "SPORE_EXE", "SPORE_DOCUMENTS_DIR", "SPORE_SUPPORT_DIR",
                                  "SPORE_D3D9MSL_CACHE", "SPORE_D3D9_FPS", "SPORE_RENDER_SCALE", "SPORE_IOS_SCALE", "SPORE_IOS_SAFE_AREA",
                                  "SPORE_ARGS", "SPORE_INPUT_SCRIPT", NULL};
    for (int i = 0; shown[i]; i++)
        if (getenv(shown[i])) fprintf(stderr, "spore-ios: %s=%s\n", shown[i], getenv(shown[i]));

    size_t guard = (size_t)getpagesize();
    uint8_t *st = mmap(NULL, GAME_STACK + guard, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (st == MAP_FAILED) { fprintf(stderr, "spore-ios: no memory for the game stack\n"); exit(1); }
    mprotect(st, guard, PROT_NONE);                       /* overflow faults instead of running into other memory */
    fprintf(stderr, "spore-ios: running the runtime on a %u MiB stack at %p\n", GAME_STACK >> 20, (void *)st);
    sp_ios_call_on_stack(st + guard + GAME_STACK, run_runtime, NULL);
    fprintf(stderr, "spore-ios: runtime returned %d\n", g_rc);
    exit(g_rc);
}

static void show_instructions(UIView *v)
{
    UILabel *l = [UILabel new];
    l.numberOfLines = 0;
    l.textAlignment = NSTextAlignmentCenter;
    l.textColor = UIColor.whiteColor;
    l.font = [UIFont systemFontOfSize:17];
    l.text = @"Spore Native needs your Spore: Galactic Adventures files.\n\n"
              "Connect the iPhone to your Mac, open it in Finder, choose Files, and drag your Spore folder "
              "(the one with SporebinEP1, DataEP1 and Data in it) onto Spore Native.\n"
              "Or copy it with the Files app to On My iPhone > Spore Native.\n\nThen open Spore Native again.";
    l.frame = CGRectInset(v.bounds, 60, 30);
    l.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [v addSubview:l];
}

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(strong, nonatomic) UIWindow *window;
@end

@implementation SceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)opts
{
    if (![scene isKindOfClass:[UIWindowScene class]]) return;
    sp_ios_scene_connect((__bridge void *)scene);
    g_game_dir = find_game();
    if (!g_game_dir) show_instructions(sp_ios_game_view());
}
- (void)sceneDidBecomeActive:(UIScene *)scene
{
    sp_ios_scene_active(1);
    if (!g_started && g_game_dir) {
        g_started = 1;
        /* a run-loop timer, not a main-queue block: the game then runs for the life of the app inside this callout,
         * and the main queue keeps being served by the run loop the pump spins */
        [self performSelector:@selector(start) withObject:nil afterDelay:0];
    }
}
- (void)start { start_game(); }
- (void)sceneWillResignActive:(UIScene *)scene { sp_ios_scene_active(0); }
/* the island changes sides when the phone turns from one landscape side to the other */
- (void)windowScene:(UIWindowScene *)ws didUpdateEffectiveGeometry:(UIWindowSceneGeometry *)previous { sp_ios_relayout(); }
- (void)sceneDidEnterBackground:(UIScene *)scene { sp_ios_scene_background(1); }
- (void)sceneWillEnterForeground:(UIScene *)scene { sp_ios_scene_background(0); }
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts { return YES; }
- (UISceneConfiguration *)application:(UIApplication *)app configurationForConnectingSceneSession:(UISceneSession *)s
                              options:(UISceneConnectionOptions *)o
{
    UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:@"Default" sessionRole:s.role];
    c.delegateClass = [SceneDelegate class];
    return c;
}
@end

int main(int argc, char *argv[])
{
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
