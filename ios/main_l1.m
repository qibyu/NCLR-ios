#import <UIKit/UIKit.h>
#import "NCLRSidebar.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMotion/CoreMotion.h>
#import <CoreHaptics/CoreHaptics.h>
#import <CoreImage/CoreImage.h>
#import <GameController/GameController.h>
#import <SceneKit/SceneKit.h>
#import <objc/runtime.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <AuthenticationServices/AuthenticationServices.h>
#import <SafariServices/SafariServices.h>
#import <QuartzCore/QuartzCore.h>
#import <stdlib.h>
#import <os/lock.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <math.h>
#include <stdint.h>
#include <limits.h>
#include <execinfo.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <netdb.h>
#include <errno.h>

extern int horizon_ios_run(const char *resources, const char *game_dir);
extern void horizon_ios_add_motion(double dx, double dy);
extern void horizon_ios_set_hardware_input(int attached, int mouse);
extern int horizon_ios_pointer_hidden(void);
extern void horizon_ios_hardware_key(uint16_t usage, int pressed, int repeat, uint8_t modifiers);
extern void horizon_ios_hardware_mouse_motion(double dx, double dy, double x, double y);
extern void horizon_ios_hardware_mouse_button(int button, int pressed);
extern void horizon_ios_hardware_mouse_scroll(double dx, double dy);
extern void horizon_ios_text_commit(const char *text);
extern void horizon_ios_set_text_input_hooks(void (*begin)(void), void (*end)(void));
extern void horizon_ios_gamepad_feed(uint32_t buttons, float lx, float ly, float rx, float ry, float lt, float rt);
extern void horizon_ios_gamepad_attached(int attached, int dualsense);
extern void horizon_ios_set_haptic_hook(void (*hook)(int kind, float strong, float weak, uint32_t millis, float extra));
extern void horizon_ios_pump_haptics(void);

// The game used to lock the iPadOS pointer while playing so a mouse dragged to
// the screen edge could not open the dock. The lock also froze the pointer for
// menus on some iPads (the position UIKit reports goes stale once locked), and a
// frozen cursor is worse than the dock gesture: iOS never locks now, the system
// pointer stays live everywhere, and the game follows it.
@interface UIViewController (NCLRPointerLock)
@end
@implementation UIViewController (NCLRPointerLock)
- (BOOL)prefersPointerLocked {
    return NO;
}
@end

@class NCLRResourcePreparer;
static NSString *const NCLRPrepareProgressNotification = @"NCLRPrepareProgress";
static NSString *const NCLRPrepareFinishedNotification = @"NCLRPrepareFinished";
static NSString *const NCLRAvatarUpdatedNotification = @"NCLRAvatarUpdated";

static char NCLRAvatarRequestKey;

static void NCLRLoadRemoteAvatar(NSString *url, UIImageView *imageView, UILabel *fallback) {
    if (!imageView) return;
    NSString *previous = objc_getAssociatedObject(imageView, &NCLRAvatarRequestKey);
    if ([previous isEqualToString:url]) return;
    objc_setAssociatedObject(imageView, &NCLRAvatarRequestKey, url, OBJC_ASSOCIATION_COPY_NONATOMIC);
    imageView.image = nil;
    imageView.hidden = NO;
    fallback.hidden = NO;
    NSURL *address = url.length ? [NSURL URLWithString:url] : nil;
    if (![address.scheme.lowercaseString isEqualToString:@"https"]) return;

    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 32;
    });
    __weak UIImageView *weakImageView = imageView;
    __weak UILabel *weakFallback = fallback;
    void (^display)(UIImage *) = ^(UIImage *image) {
        UIImageView *target = weakImageView;
        if (!target || ![objc_getAssociatedObject(target, &NCLRAvatarRequestKey) isEqualToString:url]) return;
        target.image = image;
        target.hidden = NO;
        weakFallback.hidden = NO;
        if (!image) objc_setAssociatedObject(target, &NCLRAvatarRequestKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    };
    UIImage *cached = [cache objectForKey:url];
    if (cached) {
        display(cached);
        return;
    }
    NSURLRequest *request = [NSURLRequest requestWithURL:address
        cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:12];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            UIImage *image = !error && [(NSHTTPURLResponse *)response statusCode] == 200 && data.length > 0
                ? [UIImage imageWithData:data] : nil;
            if (image) [cache setObject:image forKey:url];
            dispatch_async(dispatch_get_main_queue(), ^{ display(image); });
        }] resume];
}
@interface NCLRResourcePreparer : NSObject
+ (instancetype)shared;
- (void)prepareWithProgress:(void (^)(NSString *line))progress
                 completion:(void (^)(NSString *error))completion;
@property (nonatomic, copy) NSString *lastLine;
@property (nonatomic, assign) float progressValue;
@property (nonatomic, assign) BOOL preparing;
@property (atomic, assign) BOOL cancelRequested;
@property (nonatomic, assign) BOOL cancellable;
@property (atomic, strong) NSURLSession *downloadSession;
- (void)cancel;
@end

/// Called from the Rust assembler once per generated table, so the launcher
/// shows real progress while the phone builds the resource tree.
void NCLRAssemblyProgress(int done, int total) {
    if (total <= 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NCLRResourcePreparer *preparer = NCLRResourcePreparer.shared;
        NSString *line = [NSString stringWithFormat:@"生成资源表 %d/%d…", done, total];
        preparer.lastLine = line;
        preparer.progressValue = 0.90f + 0.06f * ((float)done / (float)total);
        [[NSNotificationCenter defaultCenter] postNotificationName:NCLRPrepareProgressNotification
                                                            object:preparer
                                                          userInfo:@{@"line": line}];
    });
}
extern const char *horizon_ios_assemble_from_jar(const char *client_jar, const char *index,
                                                 const char *store, const char *out);


static NSString *const kNCLRService = @"cn.mcfhm.launcher";
static NSString *const kNCLRAccount = @"minecraft-access-token";
static NSString *const kNCLRRefreshAccount = @"microsoft-refresh-token";
static NSString *const kNCLRClientKey = @"NCLRMicrosoftClientID";
static NSString *const kNCLRDefaultClientID = @"da723f82-1e03-48ef-b3ae-313b2e4c34ca";
static NSString *const kNCLRAccountNameKey = @"NCLRAccountName";
static NSString *const kNCLRAccountUUIDKey = @"NCLRAccountUUID";
static NSString *const kNCLRAuthClientKey = @"NCLRAuthClientID";

static NSString *NCLRAvatarURLForName(NSString *name) {
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_"] invertedSet];
    if (name.length == 0 || name.length > 16 || [name rangeOfCharacterFromSet:invalid].location != NSNotFound) return nil;
    return [NSString stringWithFormat:@"https://minotar.net/helm/%@/128", name];
}

static NSString *NCLRString(id value);
static NSString *NCLRDocuments(void);
static NSString *FHMURLQueryValue(NSString *value);

@class NCLRRootController;
typedef NS_ENUM(NSInteger, NCLRThemeMode) {
    NCLRThemeModeSystem = 0,
    NCLRThemeModeDark = 1,
    NCLRThemeModeLight = 2,
};

static BOOL NCLRDarkMode = YES;
static NCLRThemeMode NCLRThemeModeValue = NCLRThemeModeSystem;
static NSString *const kNCLRThemeKey = @"NCLRThemeDark";
static NSString *const kNCLRThemeModeKey = @"NCLRThemeMode";
static NSString *const kNCLRResourceConcurrencyKey = @"NCLRResourceDownloadConcurrency";
static NSString *const kNCLRPageTransitionBlurKey = @"NCLRPageTransitionBlurEnabled";
static NSString *const NCLRPageTransitionBlurPreferenceChangedNotification =
    @"NCLRPageTransitionBlurPreferenceChanged";

static BOOL NCLRPageTransitionBlurEnabled(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSNumber *saved = [defaults objectForKey:kNCLRPageTransitionBlurKey];
    return saved == nil ? NO : saved.boolValue;
}

// noinline + used + 外部链接是给打包检查用的：verify-launcher-ipa.sh 要在可执行文件
// 里 nm 到这个符号。static 时 IPSCCP 会把「恒返回 64」的调用点直接换成常量、函数本身
// 一起删掉，符号就没了（2026-11-30 CI 实测）。
NSInteger NCLRResourceDownloadConcurrency(void) __attribute__((noinline, used));
NSInteger NCLRResourceDownloadConcurrency(void) {
    // 强制最大并发：固定 64 路，不再读用户设置。26.3 首启要拉 5149 个资源对象
    // （约 465 MB，平均 92 KB 一个），请求几乎全是「等首字节」，并发越高往返
    // 时延摊得越薄。真扛不住时 NSURLSession 自己会排队，不需要我们提前降。
    return 64;
}

static void NCLRThemeResolveFromTraitCollection(UITraitCollection *traitCollection) {
    if (NCLRThemeModeValue == NCLRThemeModeDark) {
        NCLRDarkMode = YES;
    } else if (NCLRThemeModeValue == NCLRThemeModeLight) {
        NCLRDarkMode = NO;
    } else {
        UIUserInterfaceStyle style = traitCollection.userInterfaceStyle;
        if (style == UIUserInterfaceStyleUnspecified) {
            style = UITraitCollection.currentTraitCollection.userInterfaceStyle;
        }
        NCLRDarkMode = style != UIUserInterfaceStyleLight;
    }
}

static void NCLRThemeLoad(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSNumber *savedMode = [defaults objectForKey:kNCLRThemeModeKey];
    if ([savedMode isKindOfClass:NSNumber.class]) {
        NSInteger mode = MAX(NCLRThemeModeSystem, MIN(NCLRThemeModeLight, savedMode.integerValue));
        NCLRThemeModeValue = (NCLRThemeMode)mode;
    } else {
        NSNumber *legacyDark = [defaults objectForKey:kNCLRThemeKey];
        NCLRThemeModeValue = [legacyDark isKindOfClass:NSNumber.class]
            ? (legacyDark.boolValue ? NCLRThemeModeDark : NCLRThemeModeLight)
            : NCLRThemeModeSystem;
    }
    NCLRThemeResolveFromTraitCollection(UITraitCollection.currentTraitCollection);
}

static void NCLRThemeSet(NCLRThemeMode mode, UITraitCollection *traitCollection) {
    NCLRThemeModeValue = mode;
    [[NSUserDefaults standardUserDefaults] setInteger:mode forKey:kNCLRThemeModeKey];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kNCLRThemeKey];
    NCLRThemeResolveFromTraitCollection(traitCollection);
}

static UIUserInterfaceStyle NCLRThemeOverrideStyle(void) {
    if (NCLRThemeModeValue == NCLRThemeModeDark) return UIUserInterfaceStyleDark;
    if (NCLRThemeModeValue == NCLRThemeModeLight) return UIUserInterfaceStyleLight;
    return UIUserInterfaceStyleUnspecified;
}

/// The launcher palette is authored for the dark theme. Light mode inverts
/// near-neutral colours so backgrounds, cards, text and hairlines flip
/// together; saturated accents keep their hue.
static UIColor *FHMColorRGB(uint32_t rgb, CGFloat alpha) {
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0
                           alpha:alpha];
}

static UIColor *NCLRColor(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    if (!NCLRDarkMode) {
        if (g >= 0.65 && g - r >= 0.22 && g - b >= 0.15) {
            // Win 版成功绿 #1A7F4B
            return [UIColor colorWithRed:0.102 green:0.498 blue:0.294 alpha:a];
        }
        CGFloat hi = MAX(r, MAX(g, b));
        CGFloat lo = MIN(r, MIN(g, b));
        if (hi - lo <= 0.10 || hi <= 0.12) {
            if (hi >= 0.86) {
                // Win 版正文色 #1A1A1A
                r = 0.102; g = 0.102; b = 0.102;
            } else if (hi >= 0.30) {
                // Win 版次级文字 #4B5563
                r = 0.294; g = 0.337; b = 0.388;
            } else {
                r = 1.0 - r; g = 1.0 - g; b = 1.0 - b;
            }
        }
    }
    return [UIColor colorWithRed:r green:g blue:b alpha:a];
}

// 以下语义色与 Win 版 Themes/Light.xaml、Dark.xaml 一一对应，改色只改这里。
static UIColor *NCLRSurface(void) {
    return FHMColorRGB(NCLRDarkMode ? 0x171A20 : 0xFFFFFF, 1.0);
}

static UIColor *NCLRCanvas(void) {
    return FHMColorRGB(NCLRDarkMode ? 0x0E1014 : 0xF7F7F8, 1.0);
}

static UIColor *NCLRSunkenSurface(void) {
    return FHMColorRGB(NCLRDarkMode ? 0x1A1F27 : 0xF5F7FA, 1.0);
}

static UIColor *NCLRRaisedSurface(void) {
    return FHMColorRGB(NCLRDarkMode ? 0x1B2028 : 0xFFFFFF, 1.0);
}

static UIColor *NCLRBorder(void) {
    return FHMColorRGB(NCLRDarkMode ? 0x23272F : 0xF3F4F6, 1.0);
}

static UIColor *NCLRBorderStrong(void) {
    return FHMColorRGB(NCLRDarkMode ? 0x2F3540 : 0xE5E7EB, 1.0);
}

static UIColor *NCLRAccent(void) {
    return FHMColorRGB(0x5E6AD2, 1.0);
}

static UIColor *FHMTextPrimary(void) {
    return FHMColorRGB(NCLRDarkMode ? 0xF2F4F7 : 0x1A1A1A, 1.0);
}

static UIColor *FHMTextTertiary(void) {
    return FHMColorRGB(NCLRDarkMode ? 0x7F8794 : 0x6F7580, 1.0);
}

// 语义色：对应 Win Themes 的 Green / StatusDot / Orange / Urgent，不要再散落 RGB 字面量。
static UIColor *FHMSuccess(void) {
    return FHMColorRGB(NCLRDarkMode ? 0x4ADE80 : 0x1A7F4B, 1.0);
}

/// 服务器在线点：Win 用 StatusDot（苹果系统绿），比正文绿更亮一档。
static UIColor *FHMStatusDot(void) {
    return FHMColorRGB(NCLRDarkMode ? 0x32D74B : 0x34C759, 1.0);
}

static UIColor *FHMWarning(void) {
    return FHMColorRGB(NCLRDarkMode ? 0xF0B35E : 0x9A5A12, 1.0);
}

static UIColor *FHMUrgent(void) {
    return FHMColorRGB(NCLRDarkMode ? 0xFF6B6B : 0xD93B3B, 1.0);
}

/// 公告条底色与次级文字：深色取 Win 启动器的 #192235，浅色给一块淡靛蓝。
static UIColor *FHMAnnouncementSurface(void) {
    return NCLRDarkMode ? FHMColorRGB(0x192235, 1.0) : FHMColorRGB(0xF4F7FD, 1.0);
}

static UIColor *FHMSecondaryText(void) {
    return FHMColorRGB(NCLRDarkMode ? 0xA8B0BD : 0x4B5563, 1.0);
}

static UIColor *FHMAnnouncementAccent(NSString *level) {
    NSString *value = [level.lowercaseString copy] ?: @"";
    if ([value isEqualToString:@"urgent"]) {
        return FHMUrgent();
    }
    if ([value isEqualToString:@"warning"]) {
        return FHMColorRGB(NCLRDarkMode ? 0xF0B35E : 0x9A5A12, 1.0);
    }
    return NCLRAccent();
}

static UIColor *FHMAnnouncementSurfaceForLevel(NSString *level) {
    NSString *value = [level.lowercaseString copy] ?: @"";
    if ([value isEqualToString:@"urgent"]) {
        return FHMColorRGB(NCLRDarkMode ? 0x2E191B : 0xFDEDEC, 1.0);
    }
    if ([value isEqualToString:@"warning"]) {
        return FHMColorRGB(NCLRDarkMode ? 0x2A2116 : 0xFDF3E6, 1.0);
    }
    return FHMAnnouncementSurface();
}

static UIColor *NCLRSidebarSelectionColor(void) {
    return FHMColorRGB(NCLRDarkMode ? 0x262B45 : 0xEEF0FB, 1.0);
}

static UIColor *NCLRSidebarSelectedForeground(void) {
    return FHMColorRGB(NCLRDarkMode ? 0xF2F4F7 : 0x5E6AD2, 1.0);
}

static UIColor *NCLRSidebarUnselectedForeground(void) {
    return FHMColorRGB(NCLRDarkMode ? 0xA8B0BD : 0x4B5563, 1.0);
}

/// 公告元信息，与 Win 的 FormatMeta 一致：发布于 2026-12-01 00:42；解析不出来退回通用文案。
static NSString *FHMAnnouncementMeta(NSString *updatedAt) {
    if (updatedAt.length == 0) return @"来自繁花梦服务器";
    NSISO8601DateFormatter *parser = [[NSISO8601DateFormatter alloc] init];
    parser.formatOptions = NSISO8601DateFormatWithInternetDateTime |
        NSISO8601DateFormatWithFractionalSeconds;
    NSDate *date = [parser dateFromString:updatedAt];
    if (date == nil) {
        parser.formatOptions = NSISO8601DateFormatWithInternetDateTime;
        date = [parser dateFromString:updatedAt];
    }
    if (date == nil) return @"来自繁花梦服务器";
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"yyyy-MM-dd HH:mm";
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    });
    return [@"发布于 " stringByAppendingString:[formatter stringFromDate:date]];
}

static BOOL NCLRTokenExpired(NSString *token) {
    NSArray<NSString *> *parts = [token componentsSeparatedByString:@"."];
    if (parts.count != 3) return NO;
    NSString *payload = [[parts[1] stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                                      stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    NSUInteger padded = ((payload.length + 3) / 4) * 4;
    payload = [payload stringByPaddingToLength:padded withString:@"=" startingAtIndex:0];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:payload options:0];
    id claims = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    id expiry = [claims isKindOfClass:NSDictionary.class] ? claims[@"exp"] : nil;
    // 与 Win 版 EnsureValidAsync 一样留 5 分钟余量，避免游戏刚起就过期。
    return [expiry isKindOfClass:NSNumber.class] &&
        [expiry doubleValue] <= NSDate.date.timeIntervalSince1970 + 300.0;
}

static NSString *NCLRString(id value) {
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

static NSString *NCLRDocuments(void) {
    NSArray<NSString *> *paths =
        NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return paths.firstObject ?: NSTemporaryDirectory();
}

#pragma mark - Startup diagnostics

/// A plain-text breadcrumb trail in Documents (reachable through the Files app
/// because UIFileSharingEnabled is on). A device that crashes or shows a black
/// screen before a debugger can attach leaves its last stage and signal here,
/// which is what the iOS 17/18 reports need in order to be fixed by evidence.
static NSString *NCLRStartupLogPath(void) {
    return [NCLRDocuments() stringByAppendingPathComponent:@"nclr-startup.log"];
}

static void NCLRLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    NSString *line = [NSString stringWithFormat:@"%.3f %@\n",
                      NSDate.date.timeIntervalSince1970, message];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSString *path = NCLRStartupLogPath();
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        [data writeToFile:path atomically:YES];
        return;
    }
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) return;
    @try {
        [handle seekToEndOfFile];
        [handle writeData:data];
    } @catch (__unused NSException *exception) {
    } @finally {
        [handle closeFile];
    }
}

static char NCLRCrashLogPath[PATH_MAX];

/// Async-signal-safe enough for a last word: the path was copied at install
/// time, and only open/write/backtrace are used before re-raising.
static void NCLRWriteCrashAndReraise(int signalNumber) {
    int descriptor = open(NCLRCrashLogPath, O_WRONLY | O_APPEND | O_CREAT, 0644);
    if (descriptor >= 0) {
        char header[128];
        int length = snprintf(header, sizeof(header), "\nFATAL signal %d\n", signalNumber);
        if (length > 0) {
            ssize_t ignored = write(descriptor, header, (size_t)length);
            (void)ignored;
        }
        void *frames[64];
        int count = backtrace(frames, 64);
        backtrace_symbols_fd(frames, count, descriptor);
        close(descriptor);
    }
    signal(signalNumber, SIG_DFL);
    raise(signalNumber);
}

static void NCLRUncaughtException(NSException *exception) {
    NCLRLog(@"uncaught %@: %@\n%@", exception.name, exception.reason,
            [exception.callStackSymbols componentsJoinedByString:@"\n"]);
}

static void NCLRInstallCrashHandlers(void) {
    NSString *path = NCLRStartupLogPath();
    strlcpy(NCLRCrashLogPath, path.fileSystemRepresentation, sizeof(NCLRCrashLogPath));
    NSSetUncaughtExceptionHandler(&NCLRUncaughtException);
    const int signals[] = {SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE};
    for (size_t index = 0; index < sizeof(signals) / sizeof(signals[0]); index++) {
        signal(signals[index], NCLRWriteCrashAndReraise);
    }
}

/// Whether this display really shows extended range. The engine asks Metal for an
/// HDR10 (PQ) swapchain, and some iPads answer yes even when the panel cannot show
/// it: the picture then comes out black while the music keeps playing. Gate HDR on
/// the screen's potential EDR headroom instead; an SDR screen gets SDR output.
static BOOL NCLRDisplayOffersHDR(void) {
    if (@available(iOS 16.0, *)) {
        return UIScreen.mainScreen.potentialEDRHeadroom > 1.01;
    }
    return NO;
}

static NSString *NCLRWasmRefusalText(void) {
    NSString *path = [NCLRDocuments() stringByAppendingPathComponent:@"nclr-wasm-refusals.txt"];
    NSString *text = [NSString stringWithContentsOfFile:path
                                              encoding:NSUTF8StringEncoding
                                                 error:nil];
    return [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static void NCLRCreateDirectory(NSString *path) {
    [[NSFileManager defaultManager] createDirectoryAtPath:path
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
}

static NSString *NCLRKeychainReadAccount(NSString *account) {
    NSDictionary *query = @{
        (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService : kNCLRService,
        (__bridge id)kSecAttrAccount : account,
        (__bridge id)kSecReturnData : @YES,
        (__bridge id)kSecMatchLimit : (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess ||
        result == NULL) {
        return nil;
    }
    NSData *data = (__bridge_transfer NSData *)result;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static void NCLRKeychainWriteAccount(NSString *account, NSString *value) {
    NSDictionary *query = @{
        (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService : kNCLRService,
        (__bridge id)kSecAttrAccount : account,
    };
    if (value.length == 0) {
        SecItemDelete((__bridge CFDictionaryRef)query);
        return;
    }
    NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *update = @{(__bridge id)kSecValueData : data};
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query,
                                    (__bridge CFDictionaryRef)update);
    if (status == errSecItemNotFound) {
        NSMutableDictionary *add = [query mutableCopy];
        add[(__bridge id)kSecValueData] = data;
        add[(__bridge id)kSecAttrAccessible] =
            (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
        SecItemAdd((__bridge CFDictionaryRef)add, NULL);
    }
}

static NSString *NCLRKeychainRead(void) {
    return NCLRKeychainReadAccount(kNCLRAccount);
}

static void NCLRKeychainWrite(NSString *value) {
    NCLRKeychainWriteAccount(kNCLRAccount, value);
}

#pragma mark - Models

@interface NCLRVersion : NSObject
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *gameVersion;
@property (nonatomic, copy) NSString *loader;
@property (nonatomic, assign) BOOL installed;
- (NSDictionary *)dictionary;
+ (instancetype)fromDictionary:(NSDictionary *)dictionary;
@end

@implementation NCLRVersion
- (NSDictionary *)dictionary {
    return @{
        @"identifier" : self.identifier ?: @"",
        @"name" : self.name ?: @"",
        @"gameVersion" : self.gameVersion ?: @"",
        @"loader" : self.loader ?: @"Vanilla",
        @"installed" : @(self.installed),
    };
}
+ (instancetype)fromDictionary:(NSDictionary *)dictionary {
    NCLRVersion *version = [[NCLRVersion alloc] init];
    version.identifier = NCLRString(dictionary[@"identifier"]) ?: @"";
    version.name = NCLRString(dictionary[@"name"]) ?: version.identifier;
    version.gameVersion = NCLRString(dictionary[@"gameVersion"]) ?: version.identifier;
    version.loader = NCLRString(dictionary[@"loader"]) ?: @"Vanilla";
    version.installed = [dictionary[@"installed"] boolValue];
    return version;
}
@end


static NSString *NCLRModIdentifier(NSString *path) {
    // `.hmod` manifests are deflated; the launcher cannot inflate them without
    // linking zlib into the app target. Horizon's packer names every archive
    // `<id>.hmod`, so the file stem is the manifest id.
    (void)path;
    return nil;
}


@interface NCLRDisplayCadence : NSObject
- (void)displayTick:(CADisplayLink *)link;
@end

@implementation NCLRDisplayCadence
- (void)displayTick:(CADisplayLink *)link {
    // Keep the iOS display cadence request active. Metal presents via VSync.
    (void)link;
}
@end

// Runs on a dedicated queue so the 120 FPS render loop cannot starve the
// samples. Device motion is fused and low-pass filtered, then integrated with
// hardware timestamps so frame drops do not change the turn. The manager can
// report unavailable for a moment right after launch, and iOS stops updates
// in the background, so this controller keeps retrying while a game is
// running instead of giving up for the whole session.
// The gyro path below (NCLRGyro) reads this before the settings mirrors are
// declared later in this file; the real definition there carries the default.
static CGFloat NCLRGyroDeadzone;

@interface NCLRGyro : NSObject
@property (nonatomic, strong) CMMotionManager *motion;
@property (nonatomic, strong) NSOperationQueue *queue;
@property (nonatomic, strong) NSTimer *retry;
@property (nonatomic, weak) UIWindowScene *scene;
@property (nonatomic, assign) CGFloat sensitivity;
@property (nonatomic, assign) BOOL invertX;
@property (nonatomic, assign) BOOL invertY;
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) double direction;
+ (instancetype)shared;
- (void)startWithScene:(UIWindowScene *)scene
           sensitivity:(CGFloat)sensitivity
               invertX:(BOOL)invertX
               invertY:(BOOL)invertY;
- (void)stop;
@end

@implementation NCLRGyro
+ (instancetype)shared {
    static NCLRGyro *gyro;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gyro = [[NCLRGyro alloc] init]; });
    return gyro;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        self.queue = [NSOperationQueue new];
        self.queue.maxConcurrentOperationCount = 1;
        self.queue.qualityOfService = NSQualityOfServiceUserInteractive;
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(appBecameActive)
                       name:UIApplicationDidBecomeActiveNotification object:nil];
        [center addObserver:self selector:@selector(appResignedActive)
                       name:UIApplicationWillResignActiveNotification object:nil];
        [center addObserver:self selector:@selector(orientationChanged)
                       name:UIDeviceOrientationDidChangeNotification object:nil];
    }
    return self;
}

- (void)startWithScene:(UIWindowScene *)scene
           sensitivity:(CGFloat)sensitivity
               invertX:(BOOL)invertX
               invertY:(BOOL)invertY {
    self.scene = scene;
    self.sensitivity = sensitivity;
    self.invertX = invertX;
    self.invertY = invertY;
    self.enabled = YES;
    [self readDirection];
    [self attach];
}

- (void)stop {
    self.enabled = NO;
    [self stopUpdates];
}

- (void)appBecameActive {
    if (self.enabled) {
        [self readDirection];
        [self attach];
    }
}

- (void)appResignedActive {
    [self stopUpdates];
}

- (void)orientationChanged {
    if (self.enabled) [self readDirection];
}

// Interface orientation must be read on the main queue. The app is locked to
// landscape, so this sign only flips when the device is rotated 180 degrees.
- (void)readDirection {
    UIInterfaceOrientation orientation = self.scene.interfaceOrientation;
    self.direction = orientation == UIInterfaceOrientationLandscapeLeft ? 1.0 : -1.0;
}

- (void)stopUpdates {
    [self.motion stopDeviceMotionUpdates];
    [self.retry invalidate];
    self.retry = nil;
}

- (void)scheduleRetry {
    if (self.retry || !self.enabled) return;
    __weak typeof(self) weakSelf = self;
    self.retry = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:NO block:^(NSTimer *timer) {
        (void)timer;
        NCLRGyro *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.retry = nil;
        [strongSelf attach];
    }];
}

- (void)attach {
    if (!self.enabled) return;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (!self.motion) {
        self.motion = [CMMotionManager new];
    }
    if (self.motion.deviceMotionActive) return;
    if (!self.motion.deviceMotionAvailable) {
        [self scheduleRetry];
        return;
    }
    self.motion.deviceMotionUpdateInterval = 1.0 / 120.0;
    __block NSTimeInterval previous = 0;
    __block double smoothYaw = 0.0;
    __block double smoothPitch = 0.0;
    __weak typeof(self) weakSelf = self;
    [self.motion startDeviceMotionUpdatesToQueue:self.queue
                                     withHandler:^(CMDeviceMotion *sample, NSError *error) {
        NCLRGyro *strongSelf = weakSelf;
        if (error || !sample || !strongSelf || !strongSelf.enabled) {
            previous = 0;
            smoothYaw = smoothPitch = 0.0;
            if (error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [NCLRGyro.shared stopUpdates];
                    [NCLRGyro.shared scheduleRetry];
                });
            }
            return;
        }
        NSTimeInterval elapsed = previous > 0 ? sample.timestamp - previous : 0;
        if (elapsed <= 0 || elapsed > 0.1) {
            // The first sample only seeds the clock; a long gap resets the
            // filter. Keeping the timestamp here is what lets the next sample
            // produce motion: writing 0 back would make every frame look like
            // a first frame and discard the gyro forever.
            previous = sample.timestamp;
            smoothYaw = smoothPitch = 0.0;
            return;
        }
        previous = sample.timestamp;
        double direction = strongSelf.direction;
        double yawRate = sample.rotationRate.x;
        double pitchRate = sample.rotationRate.y;
        // Follow quick turns closely, while settling sensor noise when still.
        double speed = hypot(yawRate, pitchRate);
        double alpha = fmin(0.82, 0.18 + speed * 0.22);
        smoothYaw += alpha * (yawRate - smoothYaw);
        smoothPitch += alpha * (pitchRate - smoothPitch);
        double deadzone = NCLRGyroDeadzone;
        double yaw = fabs(smoothYaw) < deadzone ? 0.0 : smoothYaw;
        double pitch = fabs(smoothPitch) < deadzone ? 0.0 : smoothPitch;
        const double radiansToMouseUnits = 180.0 / (M_PI * 0.15);
        if (yaw || pitch) {
            CGFloat sensitivity = strongSelf.sensitivity;
            double scale = direction * elapsed * sensitivity * radiansToMouseUnits;
            double dx = (strongSelf.invertX ? -yaw : yaw) * scale;
            double dy = (strongSelf.invertY ? -pitch : pitch) * scale;
            const double maxStep = 24.0;
            dx = fmax(-maxStep, fmin(maxStep, dx));
            dy = fmax(-maxStep, fmin(maxStep, dy));
            horizon_ios_add_motion(dx, dy);
        }
    }];
}
@end

static void NCLRRunOnMain(dispatch_block_t block) {
    if (NSThread.isMainThread) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

// Raw reports can arrive at the mouse's polling rate (up to 1 kHz). They are
// merged here and sent to the engine once per displayed frame, so the main
// queue is not flooded and the view turns evenly.
static os_unfair_lock NCLRMotionLock = OS_UNFAIR_LOCK_INIT;
static float NCLRMotionDX = 0.0f;
static float NCLRMotionDY = 0.0f;
static bool NCLRMotionFlushScheduled = false;
// Mirrors of the keymap settings the motion path needs before NCLRKeymap is
// declared in this file. NCLRKeymap keeps them in step on load and on change.
static BOOL NCLRMouseInvertX = NO;
static BOOL NCLRMouseInvertY = NO;
static BOOL NCLRMouseSwapAxes = NO;
static CGFloat NCLRMouseSensitivity = 1.5;
static CGFloat NCLRGyroDeadzone = 0.006;
// The master HUD switch, mirrored here the same way as the mouse settings:
// NCLRKeymap keeps it in step on load and on change.
static BOOL NCLRHudHidden = NO;
// A controller playing hides the on-screen touch controls, like a keyboard
// and mouse do.
static BOOL NCLRGamepadAttached(void);

/// A window that resigned key stops the engine's mouse-look events until it
/// becomes key again. iOS can leave the game window resigned with nothing
/// taking its place after system UI or returning from the background, so a
/// visible window is made key when no window holds the key.
static void NCLRRestoreVisibleKeyWindow(void) {
    UIWindow *candidate = nil;
    BOOL anyKey = NO;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || window.alpha < 0.01) continue;
            if (window.isKeyWindow) anyKey = YES;
            if (!candidate) candidate = window;
        }
    }
    if (!anyKey && candidate) {
        [candidate makeKeyWindow];
    }
}

// The system pointer's position in drawable pixels, or (-1, -1) before the
// first report. The game's menu cursor follows it so clicks land under the
// visible pointer instead of a virtual cursor drifting from it.
static CGPoint NCLRPointerPixel = {-1.0, -1.0};

// Whether UIKit currently hides the system pointer. This is true only while
// iPadOS really holds the pointer lock (UIPointerLockState.isLocked). Hiding
// the pointer for a lock the system never granted leaves the game with neither
// deltas (GCMouse reports none unless the pointer is locked) nor an absolute
// pointer to fall back on, which is how camera look died until a click.
static BOOL NCLRSystemPointerHidden = NO;

static void NCLRNotePointerAtPixel(CGPoint pixel);

// The game draws its own crosshair, and a captured pointer means the player is
// turning the camera. Hide the system arrow only while the lock is really held,
// and restore it whenever the game releases the pointer or iPadOS drops the
// lock, so menus and the unlocked fallback keep a usable cursor.
@interface NCLRHiddenPointerDelegate : NSObject <UIPointerInteractionDelegate>
@end

@implementation NCLRHiddenPointerDelegate
- (UIPointerRegion *)pointerInteraction:(UIPointerInteraction *)interaction
                        regionForRequest:(UIPointerRegionRequest *)request
                           defaultRegion:(UIPointerRegion *)defaultRegion {
    UIView *view = interaction.view;
    // The interaction lives on the game's own view now, so the reported point
    // is already in that view's coordinate space: only the view's scale stands
    // between it and the drawable pixels the game counts in.
    CGFloat scale = view.contentScaleFactor > 0.0 ? view.contentScaleFactor : 1.0;
    CGPoint point = request.location;
    NCLRNotePointerAtPixel(CGPointMake(point.x * scale, point.y * scale));
    static BOOL logged;
    if (!logged) {
        logged = YES;
        NCLRLog(@"pointer: UIPointerInteraction reports positions");
    }
    return defaultRegion;
}

- (UIPointerStyle *)pointerInteraction:(UIPointerInteraction *)interaction
                         styleForRegion:(UIPointerRegion *)region {
    (void)interaction;
    (void)region;
    return NCLRSystemPointerHidden ? [UIPointerStyle hiddenPointerStyle] : nil;
}

/// `UIPointerInteraction` only asks for a region when UIKit needs one, so motion
/// inside a single region can go unreported and the menu cursor then sits still.
/// The hover recognizer reports every move; that is what the game's cursor follows
/// in menus.
- (void)hovered:(UIHoverGestureRecognizer *)recognizer {
    UIView *view = recognizer.view;
    if (!view) return;
    CGPoint point = [recognizer locationInView:view];
    CGFloat scale = view.contentScaleFactor > 0.0 ? view.contentScaleFactor : 1.0;
    NCLRNotePointerAtPixel(CGPointMake(point.x * scale, point.y * scale));
    static BOOL logged;
    if (!logged) {
        logged = YES;
        NCLRLog(@"pointer: UIHoverGestureRecognizer reports positions");
    }
}
@end

@interface NCLRHardwareInput : NSObject
@property (nonatomic, strong) GCKeyboard *keyboard;
@property (nonatomic, strong) GCMouse *mouse;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *keysDown;
@property (nonatomic, assign) BOOL capsLock;
@property (nonatomic, assign) BOOL cursorReady;
@property (nonatomic, assign) CGPoint cursor;
@property (nonatomic, assign) CGSize cursorBounds;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, strong) NSTimer *watchdog;
@property (nonatomic, assign) NSInteger keyboardMissTicks;
@property (nonatomic, assign) NSInteger mouseMissTicks;
@property (nonatomic, strong) UIPointerInteraction *pointerHiding;
@property (nonatomic, weak) UIView *pointerHidingView;
@property (nonatomic, strong) UIHoverGestureRecognizer *pointerHover;
@property (nonatomic, assign) BOOL pointerHidden;
@property (nonatomic, assign) BOOL lockDesired;
@property (nonatomic, assign) BOOL lockHeld;
@property (nonatomic, assign) BOOL leftDown;
@property (nonatomic, assign) BOOL rightDown;
@property (nonatomic, assign) BOOL middleDown;
@property (nonatomic, assign) BOOL leftLockout;
@property (nonatomic, assign) BOOL rightLockout;
@property (nonatomic, assign) BOOL middleLockout;
@property (nonatomic, assign) CGPoint lastAbsolutePixel;
@property (nonatomic, assign) BOOL hasAbsolutePixel;
@property (nonatomic, assign) NSTimeInterval lastAbsoluteTime;
@property (nonatomic, strong) NSTimer *buttonWatch;
+ (instancetype)shared;
- (void)start;
- (void)stop;
- (void)applyMotionDX:(float)deltaX dy:(float)deltaY;
- (void)notePointerAtPixel:(CGPoint)pixel;
- (void)setButton:(int)button down:(BOOL)down;
- (void)reconcileButtons;
- (void)reconcileButton:(int)button pressed:(BOOL)pressed lockout:(BOOL *)lockout;
- (void)releaseAllButtons;
- (void)refreshPointerLock;
- (void)requestPointerLock;
- (void)updateLockState;
- (void)syncSystemPointerHidden;
- (void)ensureHoverForView:(UIView *)view;
@end

@implementation NCLRHardwareInput
+ (instancetype)shared {
    static NCLRHardwareInput *input;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ input = [[NCLRHardwareInput alloc] init]; });
    return input;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _keysDown = [NSMutableSet set];
        _lastAbsolutePixel = CGPointMake(-1.0, -1.0);
    }
    return self;
}

- (void)start {
    if (self.running) return;
    self.running = YES;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:GCKeyboardDidConnectNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:GCKeyboardDidDisconnectNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:GCMouseDidConnectNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:GCMouseDidDisconnectNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:UIApplicationWillResignActiveNotification object:nil];
    [center addObserver:self selector:@selector(devicesChanged:)
                   name:UIApplicationDidEnterBackgroundNotification object:nil];
    // iPadOS grants and drops the pointer lock on its own (a system gesture, a
    // scene that stops qualifying, Escape): watch the real state instead of
    // assuming the lock follows our preference.
    [center addObserver:self selector:@selector(pointerLockStateChanged:)
                   name:UIPointerLockStateDidChangeNotification object:nil];
    [center addObserver:self selector:@selector(windowBecameKey:)
                   name:UIWindowDidBecomeKeyNotification object:nil];
    // UIKit can drop a device's handlers while the app is in the background or
    // while the system keyboard takes over. A slow tick reinstalls them even
    // when no connect notification arrives.
    self.watchdog = [NSTimer timerWithTimeInterval:1.0
                                            target:self
                                          selector:@selector(watchdogTick:)
                                          userInfo:nil
                                           repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:self.watchdog forMode:NSRunLoopCommonModes];
    // A click can change the pointer path mid-press (granting or dropping the
    // lock), and the system swallows the release with it; GameController gives
    // us no second edge. Poll the buttons so a lost release cannot leave the
    // game attacking forever; real edges still arrive first and are deduped.
    self.buttonWatch = [NSTimer timerWithTimeInterval:0.1
                                               target:self
                                             selector:@selector(buttonWatchTick:)
                                             userInfo:nil
                                              repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:self.buttonWatch forMode:NSRunLoopCommonModes];
    [self refreshDevices];
}

- (void)stop {
    if (!self.running) return;
    self.running = NO;
    [self.watchdog invalidate];
    self.watchdog = nil;
    [self.buttonWatch invalidate];
    self.buttonWatch = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    NCLRSystemPointerHidden = NO;
    [self detachKeyboard:YES];
    [self detachMouse];
    if (self.pointerHiding) {
        [self.pointerHidingView removeInteraction:self.pointerHiding];
    }
    self.pointerHiding = nil;
    self.pointerHidingView = nil;
    if (self.pointerHover) {
        [self.pointerHover.view removeGestureRecognizer:self.pointerHover];
        self.pointerHover = nil;
    }
    horizon_ios_set_hardware_input(0, 0);
    self.cursorReady = NO;
}

- (void)devicesChanged:(NSNotification *)note {
    if ([note.name isEqualToString:UIApplicationWillResignActiveNotification] ||
        [note.name isEqualToString:UIApplicationDidEnterBackgroundNotification]) {
        // Leaving the app is another place a release never arrives; the game
        // must not keep mining behind the launcher.
        [self releaseAllButtons];
    }
    __weak typeof(self) weakSelf = self;
    NCLRRunOnMain(^{ [weakSelf refreshDevices]; });
}

- (void)watchdogTick:(NSTimer *)timer {
    (void)timer;
    [self refreshDevices];
}

- (void)refreshDevices {
    NCLRRestoreVisibleKeyWindow();
    GCKeyboard *keyboard = GCKeyboard.coalescedKeyboard;
    GCMouse *mouse = GCMouse.current;
    if (!mouse) {
        mouse = GCMouse.mice.firstObject;
    }
    self.keyboardMissTicks = keyboard ? 0 : self.keyboardMissTicks + 1;
    self.mouseMissTicks = mouse ? 0 : self.mouseMissTicks + 1;
    // A Bluetooth device can briefly drop off GameController while it rekeys.
    // Keep the last device and its handlers for a few watchdog ticks so a
    // transient miss does not flap the touch controls or the mouse capture.
    GCKeyboard *wantedKeyboard = keyboard ?: (self.keyboardMissTicks >= 3 ? nil : self.keyboard);
    GCMouse *wantedMouse = mouse ?: (self.mouseMissTicks >= 3 ? nil : self.mouse);
    if (wantedKeyboard != self.keyboard ||
        (wantedKeyboard && wantedKeyboard.keyboardInput.keyChangedHandler == nil)) {
        [self detachKeyboard:YES];
        self.keyboard = wantedKeyboard;
        [self attachKeyboard:wantedKeyboard];
    }
    if (wantedMouse != self.mouse ||
        (wantedMouse && wantedMouse.mouseInput.mouseMovedHandler == nil)) {
        [self detachMouse];
        self.mouse = wantedMouse;
        [self attachMouse:wantedMouse];
    }
    BOOL hasKeyboard = self.keyboard != nil;
    BOOL hasMouse = self.mouse != nil;
    BOOL hasGamepad = NCLRGamepadAttached();
    horizon_ios_set_hardware_input(
        (hasKeyboard || hasMouse || hasGamepad || NCLRHudHidden) ? 1 : 0,
        hasMouse ? 1 : 0);
    [self refreshPointerLock];
    [self syncSystemPointerHidden];
    [self reconcileButtons];
}

- (UIWindow *)keyWindowForPointer {
    UIWindow *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.hidden || candidate.alpha < 0.01) continue;
            if (candidate.isKeyWindow) return candidate;
            if (!fallback) fallback = candidate;
        }
    }
    return fallback;
}

/// The view the game actually draws into: winit's view controller owns it, and
/// it can be inset or rotated inside the window. Attaching the pointer
/// interaction to the window instead put every reported location off by that
/// inset, which is the fixed gap between the system pointer and the game's own
/// cursor.
- (UIView *)pointerTargetView {
    UIWindow *window = [self keyWindowForPointer];
    UIView *view = window.rootViewController.view;
    return view ?: window;
}

- (void)pointerLockStateChanged:(NSNotification *)note {
    (void)note;
    // The system drops the lock by itself (its own release gesture, a scene
    // that stops qualifying). Re-derive what we hide and heal any button the
    // path change swallowed; the next click asks for the lock again.
    [self updateLockState];
}

- (void)windowBecameKey:(NSNotification *)note {
    (void)note;
    if (self.lockDesired) {
        [self requestPointerLock];
    }
    // The window may have been missing when start() first attached the pointer
    // gesture; make sure it is on the view before the state is read.
    [self ensureHoverForView:[self pointerTargetView]];
    [self updateLockState];
}

- (void)buttonWatchTick:(NSTimer *)timer {
    (void)timer;
    [self reconcileButtons];
}

- (void)updateLockState {
    BOOL locked = NO;
    if (@available(iOS 14.1, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            if (((UIWindowScene *)scene).pointerLockState.isLocked) {
                locked = YES;
                break;
            }
        }
    }
    if (locked == self.lockHeld) return;
    self.lockHeld = locked;
    [self syncSystemPointerHidden];
    // A lock transition is the one moment a button's release can go missing:
    // the press came down on one pointer path and the release leaves on the
    // other. Release everything so no mining/use latch can survive it.
    [self releaseAllButtons];
}

- (void)refreshPointerLock {
    // No pointer lock on iOS: the system pointer stays visible and moving, and
    // both the camera and the menus follow its absolute position.
    BOOL desired = NO;
    if (desired != self.lockDesired) {
        self.lockDesired = desired;
        NCLRLog(@"pointer: lock desired=%d", desired);
        // A menu opens with the lock still held: hide state has to follow the
        // new intent before UIKit answers, or the arrow stays hidden.
        [self syncSystemPointerHidden];
        [self requestPointerLock];
    }
    [self updateLockState];
}

- (void)requestPointerLock {
    UIWindow *window = [self keyWindowForPointer];
    // Ask the window's own root controller, not a presented alert: the
    // preference that matters is the one the game's window reads.
    UIViewController *controller = window.rootViewController;
    if ([controller respondsToSelector:@selector(setNeedsUpdateOfPrefersPointerLocked)]) {
        [controller setNeedsUpdateOfPrefersPointerLocked];
    }
}

- (void)reconcileButtons {
    GCMouse *mouse = self.mouse;
    if (!mouse) {
        [self setButton:0 down:NO];
        [self setButton:1 down:NO];
        [self setButton:2 down:NO];
        self.leftLockout = NO;
        self.rightLockout = NO;
        self.middleLockout = NO;
        return;
    }
    [self reconcileButton:0 pressed:mouse.mouseInput.leftButton.isPressed
                  lockout:&_leftLockout];
    [self reconcileButton:1 pressed:mouse.mouseInput.rightButton.isPressed
                  lockout:&_rightLockout];
    [self reconcileButton:2 pressed:mouse.mouseInput.middleButton.isPressed
                  lockout:&_middleLockout];
}

/// One button's polled state. A lockout means the pointer path changed mid-press
/// (granting or dropping the lock): we already told the game it came up, so the
/// physical button stays out of the game until the finger/mouse really does
/// let go, instead of silently pressing it again and wedging a mining latch.
- (void)reconcileButton:(int)button pressed:(BOOL)pressed lockout:(BOOL *)lockout {
    if (*lockout) {
        if (pressed) return;
        *lockout = NO;
    }
    [self setButton:button down:pressed];
}

/// The pointer path is about to change: release every button now, and keep the
/// physically-held ones suppressed until they are released for real.
- (void)releaseAllButtons {
    GCMouse *mouse = self.mouse;
    if (mouse) {
        self.leftLockout = mouse.mouseInput.leftButton.isPressed;
        self.rightLockout = mouse.mouseInput.rightButton.isPressed;
        self.middleLockout = mouse.mouseInput.middleButton.isPressed;
    }
    [self setButton:0 down:NO];
    [self setButton:1 down:NO];
    [self setButton:2 down:NO];
}

- (void)setButton:(int)button down:(BOOL)down {
    BOOL *slot = NULL;
    switch (button) {
        case 0: slot = &_leftDown; break;
        case 1: slot = &_rightDown; break;
        case 2: slot = &_middleDown; break;
        default: return;
    }
    if (*slot == down) return;
    *slot = down;
    horizon_ios_hardware_mouse_button(button, down ? 1 : 0);
    if (!down && self.lockDesired && !self.lockHeld) {
        // A click is the user gesture iPadOS wants before it grants back a lock
        // it dropped, and the field rule is to ask on the release: asking on
        // the press flips the pointer path in the middle of the click and
        // strands its release on the other one.
        [self requestPointerLock];
    }
}

- (void)syncSystemPointerHidden {
    UIView *view = [self pointerTargetView];
    NCLRSystemPointerHidden = self.lockDesired && self.lockHeld;
    [self ensureHoverForView:view];
    if (self.pointerHiding && self.pointerHidingView == view) {
        if (NCLRSystemPointerHidden != self.pointerHidden) {
            self.pointerHidden = NCLRSystemPointerHidden;
            [self.pointerHiding invalidate];
        }
        return;
    }
    if (self.pointerHiding) {
        [self.pointerHidingView removeInteraction:self.pointerHiding];
        self.pointerHiding = nil;
        self.pointerHidingView = nil;
    }
    if (!view) return;
    static NCLRHiddenPointerDelegate *hiddenPointer;
    if (!hiddenPointer) hiddenPointer = [NCLRHiddenPointerDelegate new];
    self.pointerHiding = [[UIPointerInteraction alloc] initWithDelegate:hiddenPointer];
    self.pointerHidingView = view;
    self.pointerHidden = NCLRSystemPointerHidden;
    [view addInteraction:self.pointerHiding];
}

/// The hover recognizer is attached once per view and survives the pointer
/// interaction being re-created for a lock change.
- (void)ensureHoverForView:(UIView *)view {
    if (!view) return;
    if (self.pointerHover && self.pointerHover.view == view) return;
    if (self.pointerHover) {
        [self.pointerHover.view removeGestureRecognizer:self.pointerHover];
        self.pointerHover = nil;
    }
    static NCLRHiddenPointerDelegate *hoverTarget;
    if (!hoverTarget) hoverTarget = [NCLRHiddenPointerDelegate new];
    UIHoverGestureRecognizer *hover =
        [[UIHoverGestureRecognizer alloc] initWithTarget:hoverTarget action:@selector(hovered:)];
    hover.cancelsTouchesInView = NO;
    [view addGestureRecognizer:hover];
    self.pointerHover = hover;
}

- (uint8_t)modifiersForInput:(GCKeyboardInput *)input {
    GCControllerButtonInput *leftShift = [input buttonForKeyCode:GCKeyCodeLeftShift];
    GCControllerButtonInput *rightShift = [input buttonForKeyCode:GCKeyCodeRightShift];
    GCControllerButtonInput *leftControl = [input buttonForKeyCode:GCKeyCodeLeftControl];
    GCControllerButtonInput *rightControl = [input buttonForKeyCode:GCKeyCodeRightControl];
    GCControllerButtonInput *leftAlt = [input buttonForKeyCode:GCKeyCodeLeftAlt];
    GCControllerButtonInput *rightAlt = [input buttonForKeyCode:GCKeyCodeRightAlt];
    GCControllerButtonInput *leftCommand = [input buttonForKeyCode:GCKeyCodeLeftGUI];
    GCControllerButtonInput *rightCommand = [input buttonForKeyCode:GCKeyCodeRightGUI];
    BOOL shift = leftShift.isPressed || rightShift.isPressed;
    BOOL control = leftControl.isPressed || rightControl.isPressed;
    BOOL alternate = leftAlt.isPressed || rightAlt.isPressed;
    BOOL command = leftCommand.isPressed || rightCommand.isPressed;
    return (shift ? 1 : 0) | (control ? 2 : 0) | (alternate ? 4 : 0) |
           (command ? 8 : 0) | (self.capsLock ? 16 : 0);
}

- (void)attachKeyboard:(GCKeyboard *)keyboard {
    if (!keyboard) return;
    __weak typeof(self) weakSelf = self;
    keyboard.keyboardInput.keyChangedHandler =
        ^(GCKeyboardInput *input, GCControllerButtonInput *key, GCKeyCode keyCode, BOOL pressed) {
        (void)key;
        NCLRRunOnMain(^{
            NCLRHardwareInput *strongSelf = weakSelf;
            if (!strongSelf) return;
            if (keyCode == GCKeyCodeCapsLock && pressed) {
                strongSelf.capsLock = !strongSelf.capsLock;
            }
            uint8_t modifiers = [strongSelf modifiersForInput:input];
            NSNumber *code = @(keyCode);
            BOOL repeat = pressed && [strongSelf.keysDown containsObject:code];
            if (pressed) {
                [strongSelf.keysDown addObject:code];
            } else {
                [strongSelf.keysDown removeObject:code];
            }
            horizon_ios_hardware_key((uint16_t)keyCode, pressed ? 1 : 0, repeat ? 1 : 0, modifiers);
        });
    };
}

- (void)detachKeyboard:(BOOL)releaseKeys {
    GCKeyboard *keyboard = self.keyboard;
    if (keyboard) {
        keyboard.keyboardInput.keyChangedHandler = nil;
    }
    self.keyboard = nil;
    if (releaseKeys) {
        for (NSNumber *code in self.keysDown) {
            horizon_ios_hardware_key((uint16_t)code.unsignedIntegerValue, 0, 0, 0);
        }
    }
    [self.keysDown removeAllObjects];
    self.capsLock = NO;
}

- (void)attachMouse:(GCMouse *)mouse {
    if (!mouse) return;
    mouse.handlerQueue = dispatch_get_main_queue();
    mouse.mouseInput.mouseMovedHandler = ^(GCMouseInput *input, float deltaX, float deltaY) {
        (void)input;
        // GameController calls this on the main queue at the mouse's report
        // rate. Passing each report straight on lets the game's own accumulator
        // feed one turn per frame; batching here added a queue hop and made the
        // view move in steps.
        [NCLRHardwareInput.shared applyMotionDX:deltaX dy:deltaY];
    };
    mouse.mouseInput.leftButton.pressedChangedHandler =
        ^(GCControllerButtonInput *button, float value, BOOL pressed) {
        (void)button; (void)value;
        NCLRRunOnMain(^{ [NCLRHardwareInput.shared setButton:0 down:pressed]; });
    };
    mouse.mouseInput.rightButton.pressedChangedHandler =
        ^(GCControllerButtonInput *button, float value, BOOL pressed) {
        (void)button; (void)value;
        NCLRRunOnMain(^{ [NCLRHardwareInput.shared setButton:1 down:pressed]; });
    };
    mouse.mouseInput.middleButton.pressedChangedHandler =
        ^(GCControllerButtonInput *button, float value, BOOL pressed) {
        (void)button; (void)value;
        NCLRRunOnMain(^{ [NCLRHardwareInput.shared setButton:2 down:pressed]; });
    };
    // The scroll wheel arrives as raw axes: vertical motion rides the first
    // axis with the sign flipped, horizontal motion the second. The game reads
    // a positive delta as a scroll up, so negate the vertical axis here.
    mouse.mouseInput.scroll.valueChangedHandler =
        ^(GCControllerDirectionPad *pad, float xValue, float yValue) {
        (void)pad;
        float horizontal = yValue;
        float vertical = -xValue;
        if (horizontal == 0.0f && vertical == 0.0f) return;
        NCLRRunOnMain(^{ horizon_ios_hardware_mouse_scroll(horizontal, vertical); });
    };
    self.cursorReady = NO;
    self.hasAbsolutePixel = NO;
    self.lastAbsolutePixel = CGPointMake(-1.0, -1.0);
    [self reconcileButtons];
    [self applyMotionDX:0.0f dy:0.0f];
}

- (void)detachMouse {
    GCMouse *mouse = self.mouse;
    if (mouse) {
        mouse.mouseInput.mouseMovedHandler = nil;
        mouse.mouseInput.leftButton.pressedChangedHandler = nil;
        mouse.mouseInput.rightButton.pressedChangedHandler = nil;
        mouse.mouseInput.middleButton.pressedChangedHandler = nil;
        mouse.mouseInput.scroll.valueChangedHandler = nil;
    }
    os_unfair_lock_lock(&NCLRMotionLock);
    NCLRMotionDX = 0.0f;
    NCLRMotionDY = 0.0f;
    NCLRMotionFlushScheduled = false;
    os_unfair_lock_unlock(&NCLRMotionLock);
    self.mouse = nil;
    for (int button = 0; button < 3; button++) {
        [self setButton:button down:NO];
    }
    self.leftLockout = NO;
    self.rightLockout = NO;
    self.middleLockout = NO;
    self.cursorReady = NO;
    self.hasAbsolutePixel = NO;
    self.lastAbsolutePixel = CGPointMake(-1.0, -1.0);
}

- (void)applyMotionDX:(float)deltaX dy:(float)deltaY {
    // Hover reports can be missed when the view appeared after start(); attach
    // on the first mouse report as well.
    [self ensureHoverForView:[self pointerTargetView]];
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow && !candidate.hidden) {
                window = candidate;
                break;
            }
        }
        if (window) break;
    }
    if (!window) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
                if (!candidate.hidden && candidate.alpha > 0.01) {
                    window = candidate;
                    break;
                }
            }
            if (window) break;
        }
    }
    UIScreen *screen = window.screen ?: UIScreen.mainScreen;
    CGSize size = window ? window.bounds.size : screen.bounds.size;
    if (size.width < 1.0 || size.height < 1.0) return;
    // The engine's hidden flag flips when a screen opens or a world starts.
    // Ask UIKit for the new lock the moment it changes; asking once per motion
    // sample made the lock re-evaluate at the mouse's report rate.
    if ((horizon_ios_pointer_hidden() != 0) != self.lockDesired) {
        [self refreshPointerLock];
    }
    UIView *surface = window.rootViewController.view;
    CGFloat scale = (surface && surface.contentScaleFactor > 0.0)
        ? surface.contentScaleFactor
        : (screen.scale > 0.0 ? screen.scale : 1.0);
    if (!self.cursorReady || !CGSizeEqualToSize(self.cursorBounds, size)) {
        self.cursor = CGPointMake(size.width * 0.5, size.height * 0.5);
        self.cursorBounds = size;
        self.cursorReady = YES;
    }
    CGFloat x = fmax(0.0, fmin(size.width - 1.0, self.cursor.x + deltaX));
    CGFloat y = fmax(0.0, fmin(size.height - 1.0, self.cursor.y + deltaY));
    self.cursor = CGPointMake(x, y);
    float dx = NCLRMouseSwapAxes ? deltaY : deltaX;
    float dy = NCLRMouseSwapAxes ? deltaX : deltaY;
    if (NCLRMouseInvertX) dx = -dx;
    if (NCLRMouseInvertY) dy = -dy;
    dx *= NCLRMouseSensitivity;
    dy *= NCLRMouseSensitivity;
    // In game only the delta matters; keep the last absolute position for the
    // clicks that land on a menu later, because GCMouse has no position of its
    // own and an unknown pointer must not pin the game cursor to (0, 0).
    if (self.lockDesired) {
        if (!self.lockHeld) {
            // The system is not locked: UIKit reports the pointer absolutely
            // and notePointerAtPixel turns that into look. GCMouse has no
            // relative motion here; forwarding any would double the turn.
            return;
        }
        CGPoint position = self.hasAbsolutePixel
            ? self.lastAbsolutePixel
            : CGPointMake(x * scale, y * scale);
        horizon_ios_hardware_mouse_motion(dx, -dy, position.x, position.y);
        return;
    }
    // Menus: follow the real system pointer while its reports are fresh; those
    // reports already carry the movement to the camera. Only when UIKit has
    // stopped reporting does GCMouse's own delta drive the cursor.
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    BOOL fresh = self.hasAbsolutePixel && now - self.lastAbsoluteTime < 0.3;
    if (fresh) {
        return;
    }
    // The synthetic position is in the same space as notePointerAtPixel's: Y
    // from the bottom of the window, which is what the game's iOS window takes.
    CGPoint absolute = CGPointMake(x * scale, y * scale);
    if (size.height > 0.0) {
        absolute.y = size.height * scale - absolute.y;
    }
    horizon_ios_hardware_mouse_motion(dx, -dy, absolute.x, absolute.y);
}

- (void)notePointerAtPixel:(CGPoint)pixel {
    CGPoint previous = self.lastAbsolutePixel;
    BOOL hadPrevious = self.hasAbsolutePixel;
    self.lastAbsolutePixel = pixel;
    self.hasAbsolutePixel = YES;
    self.lastAbsoluteTime = CFAbsoluteTimeGetCurrent();
    NCLRPointerPixel = pixel;
    // UIKit reports Y from the top, while the game's window on iOS takes the
    // pointer position with Y from the bottom: passing the raw value mirrored
    // the menu cursor vertically and the further the mouse moved the further
    // the two drifted apart. Send Y in the game's own space and keep the raw Y
    // for the movement that turns the camera.
    UIView *target = [self pointerTargetView];
    CGFloat targetScale = target.contentScaleFactor > 0.0 ? target.contentScaleFactor : 1.0;
    CGPoint absolute = pixel;
    if (target.bounds.size.height > 0.0) {
        absolute.y = target.bounds.size.height * targetScale - pixel.y;
    }
    static int logged;
    if (logged < 3) {
        logged++;
        NCLRLog(@"pointer: raw=(%.0f,%.0f) sent=(%.0f,%.0f) h=%.0f",
                pixel.x, pixel.y, absolute.x, absolute.y,
                target.bounds.size.height * targetScale);
    }
    if (!self.lockDesired) {
        // No pointer lock: the absolute position moves menus, and the movement
        // itself turns the camera while playing. Without this a menu cursor
        // sits still and the camera only moves from GCMouse's locked deltas.
        CGFloat dx = pixel.x - previous.x;
        CGFloat dy = pixel.y - previous.y;
        BOOL moved = hadPrevious && (dx != 0.0 || dy != 0.0);
        horizon_ios_hardware_mouse_motion(moved ? dx : 0.0, moved ? -dy : 0.0,
                                          absolute.x, absolute.y);
        return;
    }
    if (self.lockHeld || !hadPrevious) {
        // Locked: GCMouse is the motion source. Keep the position current so a
        // click that opens a menu lands under the pointer.
        horizon_ios_hardware_mouse_motion(0.0, 0.0, absolute.x, absolute.y);
        return;
    }
    // Playing without the lock (iPadOS refuses it in Stage Manager or Split
    // View, and drops it on its own gesture): GCMouse reports no deltas, so
    // turn the view from the pointer's own movement instead of leaving the
    // camera dead until a click wins the lock back.
    CGFloat dx = pixel.x - previous.x;
    CGFloat dy = pixel.y - previous.y;
    if (dx == 0.0 && dy == 0.0) return;
    horizon_ios_hardware_mouse_motion(dx, -dy, absolute.x, absolute.y);
}
@end

static void NCLRNotePointerAtPixel(CGPoint pixel) {
    [NCLRHardwareInput.shared notePointerAtPixel:pixel];
}

static NSString *NCLRModSwitchesPath(void) {
    return [NCLRDocuments() stringByAppendingPathComponent:@"horizon-mods.txt"];
}

static NSDictionary<NSString *, NSNumber *> *NCLRReadModSwitches(void) {
    NSString *text = [NSString stringWithContentsOfFile:NCLRModSwitchesPath()
                                               encoding:NSUTF8StringEncoding error:nil];
    NSMutableDictionary *switches = [NSMutableDictionary dictionary];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if (![line hasPrefix:@"mod."]) continue;
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *key = [line substringWithRange:NSMakeRange(3, colon.location - 3)];
        NSString *value = [[line substringFromIndex:colon.location + 1]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        switches[key] = @([value isEqualToString:@"true"]);
    }
    return switches;
}

static void NCLRWriteModSwitch(NSString *identifier, BOOL enabled, BOOL remove) {
    if (identifier.length == 0) return;
    NSString *path = NCLRModSwitchesPath();
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] ?: @"";
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSString *prefix = [NSString stringWithFormat:@"mod.%@:", identifier];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if (line.length == 0 || [line hasPrefix:prefix]) continue;
        [lines addObject:line];
    }
    if (!remove) [lines addObject:[NSString stringWithFormat:@"mod.%@:%@", identifier, enabled ? @"true" : @"false"]];
    [[lines componentsJoinedByString:@"\n"] writeToFile:path atomically:YES
        encoding:NSUTF8StringEncoding error:nil];
}

@interface NCLRMod : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, assign) unsigned long long size;
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, copy) NSString *identifier;
@end

@implementation NCLRMod
@end

#pragma mark - Keymap

static NSString *const NCLRInventoryEscape = @"inventoryEscape";
static NSString *const NCLRPauseEscape = @"pauseEscape";
static NSString *const NCLRInventoryKeyboard = @"inventoryKeyboard";
static NSString *const NCLRPauseKeyboard = @"pauseKeyboard";

static BOOL NCLRIsMenuKey(NSString *key) {
    return [key isEqualToString:NCLRInventoryEscape] || [key isEqualToString:NCLRPauseEscape] ||
        [key isEqualToString:NCLRInventoryKeyboard] || [key isEqualToString:NCLRPauseKeyboard];
}

static CGFloat NCLRKeyWidthForPosition(NSDictionary *position, NSString *key) {
    CGFloat height = [position[@"size"] doubleValue];
    CGFloat width = [position[@"width"] doubleValue];
    if (!isfinite(width) || width <= 0.0) {
        width = NCLRIsMenuKey(key) ? height * 2.2 : height;
    }
    return MAX(0.045, MIN(1.0, width));
}

@interface NCLRKeymap : NSObject
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *bindings;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *positions;
@property (nonatomic, strong) NSMutableSet<NSString *> *deletedKeys;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *triggerModes;
@property (nonatomic, strong) NSMutableSet<NSString *> *swipeThroughKeys;
@property (nonatomic, assign) CGFloat buttonSize;
@property (nonatomic, assign) CGFloat opacity;
@property (nonatomic, copy) NSString *touchMode;
@property (nonatomic, assign) BOOL dynamicJoystick;
@property (nonatomic, assign) NSInteger layoutVersion;
@property (nonatomic, assign) BOOL leftHanded;
@property (nonatomic, assign) BOOL joystickSprint;
@property (nonatomic, assign) CGFloat sensitivity;
@property (nonatomic, assign) BOOL gyroEnabled;
@property (nonatomic, assign) CGFloat gyroSensitivity;
@property (nonatomic, assign) BOOL gyroInvertX;
@property (nonatomic, assign) BOOL gyroInvertY;
@property (nonatomic, assign) NSInteger gyroSource;
@property (nonatomic, assign) CGFloat gyroDeadzone;
@property (nonatomic, assign) BOOL gamepadEnabled;
@property (nonatomic, assign) BOOL hapticEnabled;
@property (nonatomic, assign) CGFloat hapticIntensity;
@property (nonatomic, assign) CGFloat hapticSharpness;
@property (nonatomic, assign) CGFloat stickDeadzone;
@property (nonatomic, assign) CGFloat stickSensitivity;
@property (nonatomic, assign) CGFloat stickCurve;
@property (nonatomic, assign) BOOL hudHidden;
@property (nonatomic, assign) BOOL mouseInvertX;
@property (nonatomic, assign) BOOL mouseInvertY;
@property (nonatomic, assign) BOOL mouseSwapAxes;
@property (nonatomic, assign) CGFloat mouseSensitivity;
@property (nonatomic, assign) CGFloat joystickDeadzone;
@property (nonatomic, assign) BOOL sprintButton;
@property (nonatomic, assign) NSInteger buttonStyle;
@property (nonatomic, assign) BOOL iconLabels;
@property (nonatomic, strong) NSMutableSet<NSString *> *hiddenKeys;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *menuKeys;
+ (instancetype)shared;
- (BOOL)isHidden:(NSString *)key;
- (void)setHidden:(BOOL)hidden forKey:(NSString *)key;
- (void)applyPreset:(NSString *)preset;
- (void)load;
- (void)save;
- (NSString *)path;
- (void)addKey:(NSString *)key label:(NSString *)label;
- (NSString *)addMenuKey:(NSString *)key label:(NSString *)label screen:(NSInteger)screen;
- (NSString *)labelForCanvasKey:(NSString *)key;
- (BOOL)isMenuCanvasKey:(NSString *)key;
- (void)resetLayout;
@end

@implementation NCLRKeymap
+ (instancetype)shared {
    static NCLRKeymap *keymap;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keymap = [[NCLRKeymap alloc] init];
        [keymap load];
    });
    return keymap;
}

- (NSString *)path {
    return [NCLRDocuments() stringByAppendingPathComponent:@"keymap.json"];
}

- (void)load {
    self.buttonSize = 1.0;
    self.bindings = [@{
        @"forward" : @"W",
        @"back" : @"S",
        @"left" : @"A",
        @"right" : @"D",
        @"jump" : @"Space",
        @"sneak" : @"Shift",
        @"sprint" : @"Ctrl",
        @"attack" : @"MouseLeft",
        @"use" : @"MouseRight",
        @"inventory" : @"E",
        @"chat" : @"T",
        @"pause" : @"Esc",
        @"settings" : @"F1",
        @"debug" : @"F3",
        @"perspective" : @"F5",
        @"offhand" : @"F",
        @"shield" : @"MouseRight",
        @"move" : @"移动",
        NCLRInventoryEscape : @"ESC",
        NCLRPauseEscape : @"ESC",
        NCLRInventoryKeyboard : @"键盘",
        NCLRPauseKeyboard : @"键盘",
    } mutableCopy];
    self.opacity = 0.55;
    self.layoutVersion = 2;
    self.deletedKeys = [NSMutableSet set];
    self.swipeThroughKeys = [NSMutableSet set];
    self.menuKeys = [NSMutableArray array];
    self.leftHanded = NO;
    self.joystickSprint = NO;
    self.sensitivity = 1.0;
    self.gyroEnabled = NO;
    self.gyroSource = 2;
    self.gyroDeadzone = 0.006;
    self.gamepadEnabled = YES;
    self.hapticEnabled = YES;
    self.hapticIntensity = 0.85;
    self.hapticSharpness = 0.5;
    self.stickDeadzone = 0.08;
    self.stickSensitivity = 1.0;
    self.stickCurve = 0.25;
    self.hudHidden = NO;
    self.gyroSensitivity = 1.0;
    self.gyroInvertX = NO;
    self.gyroInvertY = NO;
    self.mouseInvertX = NO;
    self.mouseInvertY = NO;
    self.mouseSwapAxes = NO;
    self.mouseSensitivity = 1.5;
    self.joystickDeadzone = 0.16;
    self.sprintButton = YES;
    self.buttonStyle = 0;
    self.iconLabels = NO;
    self.hiddenKeys = [NSMutableSet setWithArray:@[@"settings", @"debug", @"perspective", @"offhand", @"shield"]];
    self.touchMode = @"crosshair";
    self.dynamicJoystick = NO;
    self.positions = [@{
        NCLRInventoryEscape : @{@"x": @0.057, @"y": @0.066, @"size": @0.092},
        NCLRPauseEscape : @{@"x": @0.057, @"y": @0.066, @"size": @0.092},
        NCLRInventoryKeyboard : @{@"x": @0.18, @"y": @0.066, @"size": @0.092},
        NCLRPauseKeyboard : @{@"x": @0.18, @"y": @0.066, @"size": @0.092},
        @"forward" : @{ @"x" : @0.10, @"y" : @0.80, @"size" : @0.10 },
        @"back" : @{ @"x" : @0.16, @"y" : @0.88, @"size" : @0.08 },
        @"left" : @{ @"x" : @0.07, @"y" : @0.88, @"size" : @0.08 },
        @"right" : @{ @"x" : @0.20, @"y" : @0.74, @"size" : @0.08 },
        @"jump" : @{ @"x" : @0.86, @"y" : @0.78, @"size" : @0.15 },
        @"sneak" : @{ @"x" : @0.72, @"y" : @0.88, @"size" : @0.09 },
        @"sprint" : @{ @"x" : @0.30, @"y" : @0.90, @"size" : @0.07 },
        @"attack" : @{ @"x" : @0.93, @"y" : @0.62, @"size" : @0.13 },
        @"use" : @{ @"x" : @0.78, @"y" : @0.64, @"size" : @0.12 },
        @"inventory" : @{ @"x" : @0.76, @"y" : @0.12, @"size" : @0.065 },
        @"chat" : @{ @"x" : @0.84, @"y" : @0.12, @"size" : @0.065 },
        @"pause" : @{ @"x" : @0.92, @"y" : @0.12, @"size" : @0.065 },
        @"settings" : @{ @"x" : @0.68, @"y" : @0.12, @"size" : @0.060 },
        @"debug" : @{ @"x" : @0.60, @"y" : @0.12, @"size" : @0.055 },
        @"perspective" : @{ @"x" : @0.52, @"y" : @0.12, @"size" : @0.055 },
        @"offhand" : @{ @"x" : @0.44, @"y" : @0.12, @"size" : @0.060 },
        @"shield" : @{ @"x" : @0.36, @"y" : @0.12, @"size" : @0.060 },
        @"keyboard" : @{ @"x" : @0.66, @"y" : @0.12, @"size" : @0.065 },
        @"move" : @{ @"x" : @0.14, @"y" : @0.74, @"size" : @0.28 },
    } mutableCopy];
    NSData *data = [NSData dataWithContentsOfFile:self.path];
    if (data.length == 0) {
        [self save];
        return;
    }
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:[NSDictionary class]]) {
        return;
    }
    NSNumber *size = json[@"buttonSize"];
    if ([size isKindOfClass:[NSNumber class]]) {
        self.buttonSize = MAX(0.5, MIN(2.0, size.doubleValue));
    }
    NSNumber *opacity = json[@"opacity"];
    if ([opacity isKindOfClass:[NSNumber class]]) {
        self.opacity = MAX(0.15, MIN(1.0, opacity.doubleValue));
    }
    NSString *mode = NCLRString(json[@"touchMode"]);
    if (mode.length > 0) {
        self.touchMode = mode;
    }
    NSNumber *dynamic = json[@"dynamicJoystick"];
    if ([dynamic isKindOfClass:[NSNumber class]]) {
        self.dynamicJoystick = dynamic.boolValue;
    }
    NSNumber *left = json[@"leftHanded"];
    if ([left isKindOfClass:[NSNumber class]]) self.leftHanded = left.boolValue;
    NSNumber *joystickSprint = json[@"joystickSprint"];
    if ([joystickSprint isKindOfClass:[NSNumber class]]) self.joystickSprint = joystickSprint.boolValue;
    NSNumber *gyroEnabled = json[@"gyroEnabled"];
    if ([gyroEnabled isKindOfClass:NSNumber.class]) self.gyroEnabled = gyroEnabled.boolValue;
    // Migration: an older keymap with the device gyro on keeps that source; a
    // fresh install defaults to the DualSense's own gyro (gyroSource 2).
    if (json[@"gyroSource"] == nil && self.gyroEnabled) self.gyroSource = 1;
    NSNumber *gyroSource = json[@"gyroSource"];
    if ([gyroSource isKindOfClass:NSNumber.class]) {
        self.gyroSource = MAX(0, MIN(2, gyroSource.integerValue));
    }
    self.gyroEnabled = self.gyroSource != 0;
    NSNumber *gyroDeadzone = json[@"gyroDeadzone"];
    if ([gyroDeadzone isKindOfClass:NSNumber.class] && isfinite(gyroDeadzone.doubleValue)) {
        self.gyroDeadzone = MAX(0.0, MIN(0.05, gyroDeadzone.doubleValue));
    }
    NSNumber *gamepadEnabled = json[@"gamepadEnabled"];
    if ([gamepadEnabled isKindOfClass:NSNumber.class]) self.gamepadEnabled = gamepadEnabled.boolValue;
    NSNumber *hapticEnabled = json[@"hapticEnabled"];
    if ([hapticEnabled isKindOfClass:NSNumber.class]) self.hapticEnabled = hapticEnabled.boolValue;
    NSNumber *hapticIntensity = json[@"hapticIntensity"];
    if ([hapticIntensity isKindOfClass:NSNumber.class] && isfinite(hapticIntensity.doubleValue)) {
        self.hapticIntensity = MAX(0.0, MIN(1.5, hapticIntensity.doubleValue));
    }
    NSNumber *hapticSharpness = json[@"hapticSharpness"];
    if ([hapticSharpness isKindOfClass:NSNumber.class] && isfinite(hapticSharpness.doubleValue)) {
        self.hapticSharpness = MAX(0.0, MIN(1.0, hapticSharpness.doubleValue));
    }
    NSNumber *stickDeadzone = json[@"stickDeadzone"];
    if ([stickDeadzone isKindOfClass:NSNumber.class] && isfinite(stickDeadzone.doubleValue)) {
        self.stickDeadzone = MAX(0.0, MIN(0.5, stickDeadzone.doubleValue));
    }
    NSNumber *stickSensitivity = json[@"stickSensitivity"];
    if ([stickSensitivity isKindOfClass:NSNumber.class] && isfinite(stickSensitivity.doubleValue)) {
        self.stickSensitivity = MAX(0.25, MIN(3.0, stickSensitivity.doubleValue));
    }
    NSNumber *stickCurve = json[@"stickCurve"];
    if ([stickCurve isKindOfClass:NSNumber.class] && isfinite(stickCurve.doubleValue)) {
        self.stickCurve = MAX(0.0, MIN(1.0, stickCurve.doubleValue));
    }
    NSNumber *hudHidden = json[@"hudHidden"];
    if ([hudHidden isKindOfClass:NSNumber.class]) self.hudHidden = hudHidden.boolValue;
    NCLRHudHidden = self.hudHidden;
    NSNumber *gyroInvertX = json[@"gyroInvertX"];
    NSNumber *gyroInvertY = json[@"gyroInvertY"];
    if ([gyroInvertX isKindOfClass:NSNumber.class]) self.gyroInvertX = gyroInvertX.boolValue;
    if ([gyroInvertY isKindOfClass:NSNumber.class]) self.gyroInvertY = gyroInvertY.boolValue;
    NSNumber *gyroSensitivity = json[@"gyroSensitivity"];
    if ([gyroSensitivity isKindOfClass:NSNumber.class] && isfinite(gyroSensitivity.doubleValue)) {
        self.gyroSensitivity = MAX(0.25, MIN(2.5, gyroSensitivity.doubleValue));
    }
    NSNumber *mouseInvertX = json[@"mouseInvertX"];
    NSNumber *mouseInvertY = json[@"mouseInvertY"];
    NSNumber *mouseSwapAxes = json[@"mouseSwapAxes"];
    if ([mouseInvertX isKindOfClass:NSNumber.class]) self.mouseInvertX = mouseInvertX.boolValue;
    if ([mouseInvertY isKindOfClass:NSNumber.class]) self.mouseInvertY = mouseInvertY.boolValue;
    if ([mouseSwapAxes isKindOfClass:NSNumber.class]) self.mouseSwapAxes = mouseSwapAxes.boolValue;
    NSNumber *mouseSensitivity = json[@"mouseSensitivity"];
    if ([mouseSensitivity isKindOfClass:NSNumber.class] && isfinite(mouseSensitivity.doubleValue)) {
        self.mouseSensitivity = MAX(0.5, MIN(5.0, mouseSensitivity.doubleValue));
    }
    NCLRMouseInvertX = self.mouseInvertX;
    NCLRMouseInvertY = self.mouseInvertY;
    NCLRMouseSwapAxes = self.mouseSwapAxes;
    NCLRMouseSensitivity = self.mouseSensitivity;
    NCLRGyroDeadzone = self.gyroDeadzone;
    NSNumber *sensitivity = json[@"sensitivity"];
    if ([sensitivity isKindOfClass:[NSNumber class]]) {
        self.sensitivity = MAX(0.3, MIN(2.5, sensitivity.doubleValue));
    }
    if ([json[@"triggerModes"] isKindOfClass:NSDictionary.class]) {
        self.triggerModes = [json[@"triggerModes"] mutableCopy];
    }
    NSArray *swipeThrough = json[@"swipeThrough"];
    if ([swipeThrough isKindOfClass:NSArray.class]) {
        [self.swipeThroughKeys removeAllObjects];
        for (id key in swipeThrough) {
            if ([key isKindOfClass:NSString.class]) [self.swipeThroughKeys addObject:key];
        }
    }
    NSNumber *deadzone = json[@"joystickDeadzone"];
    if ([deadzone isKindOfClass:[NSNumber class]]) {
        self.joystickDeadzone = MAX(0.05, MIN(0.35, deadzone.doubleValue));
    }
    NSNumber *sprintButton = json[@"sprintButton"];
    if ([sprintButton isKindOfClass:[NSNumber class]]) {
        self.sprintButton = sprintButton.boolValue;
    }
    NSNumber *buttonStyle = json[@"buttonStyle"];
    if ([buttonStyle isKindOfClass:[NSNumber class]]) {
        self.buttonStyle = MAX(0, MIN(2, buttonStyle.integerValue));
    }
    NSNumber *iconLabels = json[@"iconLabels"];
    if ([iconLabels isKindOfClass:[NSNumber class]]) {
        self.iconLabels = iconLabels.boolValue;
    }
    NSDictionary *saved = json[@"bindings"];
    if ([saved isKindOfClass:[NSDictionary class]]) {
        for (NSString *key in saved) {
            NSString *value = NCLRString(saved[key]);
            if (key.length > 0 && value.length > 0) {
                self.bindings[key] = value;
            }
        }
    }
    NSDictionary *layout = json[@"layout"];
    if ([layout isKindOfClass:[NSDictionary class]]) {
        for (NSString *key in layout) {
            id value = layout[key];
            if (![value isKindOfClass:NSDictionary.class]) continue;
            NSNumber *x = value[@"x"], *y = value[@"y"], *size = value[@"size"], *width = value[@"width"];
            if (![x isKindOfClass:NSNumber.class] || ![y isKindOfClass:NSNumber.class] ||
                !isfinite(x.doubleValue) || !isfinite(y.doubleValue) ||
                x.doubleValue < 0 || x.doubleValue > 1 || y.doubleValue < 0 || y.doubleValue > 1) continue;
            if (![size isKindOfClass:NSNumber.class] || !isfinite(size.doubleValue)) {
                size = self.positions[key][@"size"] ?: @0.12;
            }
            CGFloat widthValue = [width isKindOfClass:NSNumber.class] && isfinite(width.doubleValue)
                ? width.doubleValue : (NCLRIsMenuKey(key) ? size.doubleValue * 2.2 : size.doubleValue);
            self.positions[key] = @{@"x": x, @"y": y,
                                    @"size": @(MAX(0.045, MIN(0.45, size.doubleValue))),
                                    @"width": @(MAX(0.045, MIN(1.0, widthValue)))};

        }
    }
    NSArray *menuKeys = json[@"menuKeys"];
    if ([menuKeys isKindOfClass:NSArray.class]) {
        [self.menuKeys removeAllObjects];
        for (id raw in menuKeys) {
            if (![raw isKindOfClass:NSDictionary.class]) continue;
            NSString *identifier = NCLRString(raw[@"id"]);
            NSString *screen = NCLRString(raw[@"screen"]);
            NSString *label = NCLRString(raw[@"label"]);
            BOOL validScreen = [screen isEqualToString:@"inventory"] || [screen isEqualToString:@"pause"];
            if (identifier.length == 0 || !validScreen ||
                ![label isKindOfClass:NSString.class] || label.length == 0) continue;
            [self.menuKeys addObject:[@{@"id": identifier, @"screen": screen, @"label": label} mutableCopy]];
            if (self.positions[identifier] == nil) {
                self.positions[identifier] = @{@"x": @0.5, @"y": @0.5,
                                               @"size": @0.12, @"width": @0.12};
            }
        }
    }
    NSArray *deleted = json[@"deletedKeys"];
    if ([deleted isKindOfClass:NSArray.class]) {
        for (id key in deleted) {
            if ([key isKindOfClass:NSString.class]) [self.deletedKeys addObject:key];
        }
    }
    NSArray *hidden = json[@"hidden"];
    if ([hidden isKindOfClass:[NSArray class]]) {
        [self.hiddenKeys removeAllObjects];
        for (NSString *key in hidden) {
            if ([key isKindOfClass:[NSString class]]) [self.hiddenKeys addObject:key];
        }
    }
    // The system-keyboard control is now a persistent, editable overlay.
    [self.hiddenKeys removeObject:@"keyboard"];
    [self.deletedKeys removeObject:@"keyboard"];
    if (self.bindings[@"keyboard"] == nil) {
        self.bindings[@"keyboard"] = @"键盘";
    }
    if (self.positions[@"keyboard"] == nil) {
        self.positions[@"keyboard"] = @{ @"x" : @0.66, @"y" : @0.12,
                                         @"size" : @0.075, @"width" : @0.075 };
    }
    if (self.bindings[@"move"] == nil) {
        self.bindings[@"move"] = @"移动";
    }
    if (self.positions[@"move"] == nil) {
        self.positions[@"move"] = @{ @"x" : @0.16, @"y" : @0.78, @"size" : @0.30 };
    }
}

- (void)addKey:(NSString *)key label:(NSString *)label {
    if (key.length == 0) {
        return;
    }
    if ([key isEqualToString:@"keyboard"]) {
        // The keyboard control ships hidden by default; adding it from the
        // picker means making that control visible and placing it.
        self.bindings[key] = label.length > 0 ? label : @"系统键盘";
        [self.deletedKeys removeObject:key];
        [self.hiddenKeys removeObject:key];
        if (self.positions[key] == nil) {
            self.positions[key] = @{ @"x" : @0.50, @"y" : @0.50,
                                      @"size" : @0.075, @"width" : @0.075 };
        }
        return;
    }
    if ([self.deletedKeys containsObject:key]) {
        [self.deletedKeys removeObject:key];
        return;
    }
    if (self.bindings[key] != nil) {
        return;
    }
    self.bindings[key] = label.length > 0 ? label : key;
    self.positions[key] = @{ @"x" : @0.50, @"y" : @0.50, @"size" : @0.12, @"width" : @0.12 };
}

- (NSString *)addMenuKey:(NSString *)key label:(NSString *)label screen:(NSInteger)screen {
    NSString *screenName = screen == 1 ? @"inventory" : @"pause";
    NSString *identifier = [NSString stringWithFormat:@"menu.%@.%@",
                            screenName, NSUUID.UUID.UUIDString.lowercaseString];
    NSDictionary *item = @{@"id": identifier, @"screen": screenName,
                           @"label": label.length > 0 ? label : key,
                           @"x": @0.50, @"y": @0.30,
                           @"size": @0.12, @"width": @0.12};
    [self.menuKeys addObject:[item mutableCopy]];
    self.positions[identifier] = @{@"x": @0.50, @"y": @0.30,
                                   @"size": @0.12, @"width": @0.12};
    return identifier;
}

- (BOOL)isMenuCanvasKey:(NSString *)key {
    for (NSDictionary *item in self.menuKeys) {
        if ([item[@"id"] isEqual:key]) return YES;
    }
    return NO;
}

- (NSString *)labelForCanvasKey:(NSString *)key {
    for (NSDictionary *item in self.menuKeys) {
        if ([item[@"id"] isEqual:key]) return item[@"label"];
    }
    return self.bindings[key] ?: key;
}

- (void)resetLayout {
    [self.deletedKeys removeAllObjects];
    [self.menuKeys removeAllObjects];
    self.positions = [@{
        NCLRInventoryEscape : @{@"x": @0.057, @"y": @0.066, @"size": @0.092},
        NCLRPauseEscape : @{@"x": @0.057, @"y": @0.066, @"size": @0.092},
        NCLRInventoryKeyboard : @{@"x": @0.18, @"y": @0.066, @"size": @0.092},
        NCLRPauseKeyboard : @{@"x": @0.18, @"y": @0.066, @"size": @0.092},
        @"forward" : @{ @"x" : @0.10, @"y" : @0.80, @"size" : @0.10 },
        @"back" : @{ @"x" : @0.16, @"y" : @0.88, @"size" : @0.08 },
        @"left" : @{ @"x" : @0.07, @"y" : @0.88, @"size" : @0.08 },
        @"right" : @{ @"x" : @0.20, @"y" : @0.74, @"size" : @0.08 },
        @"jump" : @{ @"x" : @0.86, @"y" : @0.78, @"size" : @0.15 },
        @"sneak" : @{ @"x" : @0.72, @"y" : @0.88, @"size" : @0.09 },
        @"sprint" : @{ @"x" : @0.30, @"y" : @0.90, @"size" : @0.07 },
        @"attack" : @{ @"x" : @0.93, @"y" : @0.62, @"size" : @0.13 },
        @"use" : @{ @"x" : @0.78, @"y" : @0.64, @"size" : @0.12 },
        @"inventory" : @{ @"x" : @0.76, @"y" : @0.12, @"size" : @0.065 },
        @"chat" : @{ @"x" : @0.84, @"y" : @0.12, @"size" : @0.065 },
        @"pause" : @{ @"x" : @0.92, @"y" : @0.12, @"size" : @0.065 },
        @"settings" : @{ @"x" : @0.68, @"y" : @0.12, @"size" : @0.060 },
        @"debug" : @{ @"x" : @0.60, @"y" : @0.12, @"size" : @0.055 },
        @"perspective" : @{ @"x" : @0.52, @"y" : @0.12, @"size" : @0.055 },
        @"offhand" : @{ @"x" : @0.44, @"y" : @0.12, @"size" : @0.060 },
        @"shield" : @{ @"x" : @0.36, @"y" : @0.12, @"size" : @0.060 },
        @"keyboard" : @{ @"x" : @0.66, @"y" : @0.12, @"size" : @0.065 },
        @"move" : @{ @"x" : @0.14, @"y" : @0.74, @"size" : @0.28 },
    } mutableCopy];
    [self.hiddenKeys setSet:[NSSet setWithArray:@[@"settings", @"debug", @"perspective", @"offhand", @"shield"]]];
    [self.swipeThroughKeys removeAllObjects];
}

- (BOOL)isHidden:(NSString *)key {
    return [self.hiddenKeys containsObject:key];
}

- (void)setHidden:(BOOL)hidden forKey:(NSString *)key {
    if (key.length == 0) return;
    if (hidden) {
        [self.hiddenKeys addObject:key];
    } else {
        [self.hiddenKeys removeObject:key];
    }
}

- (void)applyPreset:(NSString *)preset {
    NSDictionary *inventoryEscape = self.positions[NCLRInventoryEscape];
    NSDictionary *pauseEscape = self.positions[NCLRPauseEscape];
    NSDictionary *inventoryKeyboard = self.positions[NCLRInventoryKeyboard];
    NSDictionary *pauseKeyboard = self.positions[NCLRPauseKeyboard];
    if ([preset isEqualToString:@"classic"]) {
        self.positions = [@{
            @"forward" : @{ @"x" : @0.13, @"y" : @0.76, @"size" : @0.16 },
            @"back" : @{ @"x" : @0.24, @"y" : @0.86, @"size" : @0.10 },
            @"left" : @{ @"x" : @0.08, @"y" : @0.86, @"size" : @0.10 },
            @"right" : @{ @"x" : @0.24, @"y" : @0.66, @"size" : @0.10 },
            @"jump" : @{ @"x" : @0.92, @"y" : @0.78, @"size" : @0.16 },
            @"sneak" : @{ @"x" : @0.81, @"y" : @0.88, @"size" : @0.10 },
            @"sprint" : @{ @"x" : @0.72, @"y" : @0.78, @"size" : @0.10 },
            @"attack" : @{ @"x" : @0.80, @"y" : @0.62, @"size" : @0.16 },
            @"use" : @{ @"x" : @0.92, @"y" : @0.48, @"size" : @0.16 },
            @"inventory" : @{ @"x" : @0.72, @"y" : @0.95, @"size" : @0.08 },
            @"chat" : @{ @"x" : @0.84, @"y" : @0.12, @"size" : @0.065 },
            @"pause" : @{ @"x" : @0.92, @"y" : @0.12, @"size" : @0.065 },
            @"settings" : @{ @"x" : @0.68, @"y" : @0.12, @"size" : @0.060 },
            @"debug" : @{ @"x" : @0.60, @"y" : @0.12, @"size" : @0.055 },
            @"perspective" : @{ @"x" : @0.52, @"y" : @0.12, @"size" : @0.055 },
            @"offhand" : @{ @"x" : @0.44, @"y" : @0.12, @"size" : @0.060 },
            @"shield" : @{ @"x" : @0.36, @"y" : @0.12, @"size" : @0.060 },
            @"keyboard" : @{ @"x" : @0.66, @"y" : @0.12, @"size" : @0.065 },
            @"move" : @{ @"x" : @0.16, @"y" : @0.78, @"size" : @0.30 },
        } mutableCopy];
        [self.hiddenKeys removeAllObjects];
    } else {
        [self resetLayout];
        if ([preset isEqualToString:@"minimal"]) {
            [self.hiddenKeys addObjectsFromArray:@[@"chat", @"inventory"]];
        }
    }
    if (inventoryEscape) self.positions[NCLRInventoryEscape] = inventoryEscape;
    if (pauseEscape) self.positions[NCLRPauseEscape] = pauseEscape;
    if (inventoryKeyboard) self.positions[NCLRInventoryKeyboard] = inventoryKeyboard;
    if (pauseKeyboard) self.positions[NCLRPauseKeyboard] = pauseKeyboard;
}

- (void)save {
    NSDictionary *json = @{
        @"layoutVersion" : @(self.layoutVersion),
        @"buttonSize" : @(self.buttonSize),
        @"opacity" : @(self.opacity),
        @"touchMode" : self.touchMode ?: @"crosshair",
        @"dynamicJoystick" : @(self.dynamicJoystick),
        @"leftHanded" : @(self.leftHanded),
        @"joystickSprint" : @(self.joystickSprint),
        @"sensitivity" : @(self.sensitivity),
        @"gyroEnabled" : @(self.gyroEnabled),
        @"gyroSource" : @(self.gyroSource),
        @"gyroDeadzone" : @(self.gyroDeadzone),
        @"gyroSensitivity" : @(self.gyroSensitivity),
        @"gyroInvertX" : @(self.gyroInvertX),
        @"gyroInvertY" : @(self.gyroInvertY),
        @"gamepadEnabled" : @(self.gamepadEnabled),
        @"hapticEnabled" : @(self.hapticEnabled),
        @"hapticIntensity" : @(self.hapticIntensity),
        @"hapticSharpness" : @(self.hapticSharpness),
        @"stickDeadzone" : @(self.stickDeadzone),
        @"stickSensitivity" : @(self.stickSensitivity),
        @"stickCurve" : @(self.stickCurve),
        @"hudHidden" : @(self.hudHidden),
        @"mouseInvertX" : @(self.mouseInvertX),
        @"mouseInvertY" : @(self.mouseInvertY),
        @"mouseSwapAxes" : @(self.mouseSwapAxes),
        @"mouseSensitivity" : @(self.mouseSensitivity),
        @"joystickDeadzone" : @(self.joystickDeadzone),
        @"sprintButton" : @(self.sprintButton),
        @"buttonStyle" : @(self.buttonStyle),
        @"iconLabels" : @(self.iconLabels),
        @"hidden" : self.hiddenKeys.allObjects ?: @[],
        @"deletedKeys" : self.deletedKeys.allObjects ?: @[],
        @"menuKeys" : self.menuKeys ?: @[],
        @"bindings" : self.bindings ?: @{},
        @"layout" : self.positions ?: @{},
        @"triggerModes" : self.triggerModes ?: @{},
        @"swipeThrough" : self.swipeThroughKeys.allObjects ?: @[],
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:json
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:nil];
    [data writeToFile:self.path atomically:YES];
}
@end

// A DualSense (or any extended pad) through GameController: buttons, sticks
// and triggers feed the engine's pad reader once per display frame, its own
// gyroscope turns the camera, and its haptics play the game's vibration
// steps. GCController has no relative pointer, so the right stick and the
// gyro both land in the engine's look accumulator (horizon_ios_add_motion),
// exactly where the device gyro's samples go.
@interface NCLRGamepad : NSObject
@property (nonatomic, strong) GCController *controller;
@property (nonatomic, assign) BOOL dualSense;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, strong) dispatch_source_t timer;
@property (nonatomic, strong) CHHapticEngine *engine;
@property (nonatomic, assign) double smoothYaw;
@property (nonatomic, assign) double smoothPitch;
@property (nonatomic, assign) NSTimeInterval previousSample;
@property (nonatomic, assign) BOOL motionSeeded;
+ (instancetype)shared;
- (void)start;
- (void)stop;
- (BOOL)attached;
- (void)refresh;
- (void)refreshForTest;
- (void)playHapticKind:(int)kind strong:(float)strong weak:(float)weak
                millis:(uint32_t)millis extra:(float)extra;
@end

@implementation NCLRGamepad
+ (instancetype)shared {
    static NCLRGamepad *gamepad;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gamepad = [[NCLRGamepad alloc] init]; });
    return gamepad;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(devicesChanged)
                       name:GCControllerDidConnectNotification object:nil];
        [center addObserver:self selector:@selector(devicesChanged)
                       name:GCControllerDidDisconnectNotification object:nil];
        [center addObserver:self selector:@selector(devicesChanged)
                       name:UIApplicationDidBecomeActiveNotification object:nil];
        [center addObserver:self selector:@selector(appResignedActive)
                       name:UIApplicationWillResignActiveNotification object:nil];
    }
    return self;
}

- (void)start {
    if (self.started) return;
    self.started = YES;
    if (!self.timer) {
        __weak typeof(self) weakSelf = self;
        self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
            dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
        dispatch_source_set_timer(self.timer, DISPATCH_TIME_NOW,
                                  8.333 * NSEC_PER_MSEC, 2 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(self.timer, ^{
            NCLRGamepad *strongSelf = weakSelf;
            if (strongSelf) [strongSelf pollTick];
        });
    }
    dispatch_resume(self.timer);
    NCLRRunOnMain(^{ [self refresh]; });
}

- (void)stop {
    if (!self.started) return;
    self.started = NO;
    if (self.timer) {
        dispatch_source_cancel(self.timer);
        self.timer = nil;
    }
    NCLRRunOnMain(^{
        if (self.controller) self.controller.motion.sensorsActive = NO;
        self.controller = nil;
        self.engine = nil;
        self.dualSense = NO;
        self.motionSeeded = NO;
        horizon_ios_gamepad_attached(0, 0);
        [NCLRHardwareInput.shared refreshDevices];
    });
}

- (BOOL)attached {
    return self.controller != nil;
}

- (void)devicesChanged {
    NCLRRunOnMain(^{ [self refresh]; });
}

- (void)appResignedActive {
    NCLRRunOnMain(^{
        self.engine = nil;
        if (self.controller) self.controller.motion.sensorsActive = NO;
    });
}

- (BOOL)isDualSense:(GCController *)controller {
    if (!controller.physicalInputProfile) return NO;
    Class dualSenseClass = NSClassFromString(@"GCDualSenseGamepad");
    if (dualSenseClass && [controller.physicalInputProfile isKindOfClass:dualSenseClass]) {
        return YES;
    }
    NSString *vendor = controller.vendorName ?: @"";
    return [vendor localizedCaseInsensitiveContainsString:@"DualSense"];
}

// Picks the first pad with an extended profile and wires its motion sensors.
- (void)refresh {
    if (!self.started) return;
    GCController *wanted = nil;
    for (GCController *candidate in GCController.controllers) {
        if (candidate.extendedGamepad) {
            wanted = candidate;
            break;
        }
    }
    if (wanted == self.controller) {
        if (wanted && self.dualSense) {
            wanted.motion.sensorsActive = NCLRKeymap.shared.gyroSource == 2;
        }
        return;
    }
    if (self.controller) self.controller.motion.sensorsActive = NO;
    self.controller = wanted;
    self.engine = nil;
    self.motionSeeded = NO;
    self.dualSense = wanted ? [self isDualSense:wanted] : NO;
    if (wanted && self.dualSense) {
        wanted.motion.sensorsActive = NCLRKeymap.shared.gyroSource == 2;
    }
    BOOL attached = wanted != nil;
    horizon_ios_gamepad_attached(attached ? 1 : 0, (attached && self.dualSense) ? 1 : 0);
    // The on-screen touch controls hide while a pad plays, as they do for a
    // keyboard and mouse.
    [NCLRHardwareInput.shared refreshDevices];
    NCLRLog(@"gamepad: %@ attached=%d dualsense=%d",
            attached ? (self.dualSense ? @"DualSense" : @"gamepad") : @"none",
            attached, self.dualSense);
}

// Deadzone, response curve and sensitivity the launcher's own sliders set, on
// top of the game's controller settings.
- (float)shaped:(float)raw {
    NCLRKeymap *keymap = NCLRKeymap.shared;
    float deadzone = keymap.stickDeadzone;
    float magnitude = fabsf(raw);
    if (magnitude <= deadzone) return 0.0f;
    float sign = raw < 0.0f ? -1.0f : 1.0f;
    float norm = (magnitude - deadzone) / (1.0f - deadzone);
    float curve = keymap.stickCurve;
    float shaped = curve <= 0.0f ? norm
        : (1.0f - curve) * norm + curve * norm * norm * norm;
    return sign * shaped * keymap.stickSensitivity;
}

- (void)pollTick {
    if (!self.started) return;
    horizon_ios_pump_haptics();
    if (!NCLRKeymap.shared.gamepadEnabled) {
        // Input switched off: release everything the pad held.
        horizon_ios_gamepad_feed(0, 0, 0, 0, 0, 0, 0);
        return;
    }
    GCController *controller = self.controller;
    if (!controller) return;
    GCExtendedGamepad *pad = controller.extendedGamepad;
    if (!pad) return;
    // Horizon's own button order: south, east, west, north, lb, rb, lt, rt,
    // select, start, ls, rs, dpad up/down/left/right.
    uint32_t bits = 0;
    GCControllerButtonInput *touchpadPrimary = nil;
    if (self.dualSense) {
        Class dualSenseClass = NSClassFromString(@"GCDualSenseGamepad");
        if (dualSenseClass && [controller.physicalInputProfile isKindOfClass:dualSenseClass]) {
            touchpadPrimary = ((GCDualSenseGamepad *)controller.physicalInputProfile).touchpadButtonPrimary;
        }
    }
    BOOL select = pad.buttonOptions.isPressed || (touchpadPrimary && touchpadPrimary.isPressed);
    if (pad.buttonA.isPressed) bits |= 1u << 0;
    if (pad.buttonB.isPressed) bits |= 1u << 1;
    if (pad.buttonX.isPressed) bits |= 1u << 2;
    if (pad.buttonY.isPressed) bits |= 1u << 3;
    if (pad.leftShoulder.isPressed) bits |= 1u << 4;
    if (pad.rightShoulder.isPressed) bits |= 1u << 5;
    if (pad.leftTrigger.value > 0.5f) bits |= 1u << 6;
    if (pad.rightTrigger.value > 0.5f) bits |= 1u << 7;
    if (select) bits |= 1u << 8;
    if (pad.buttonMenu.isPressed) bits |= 1u << 9;
    if (pad.leftThumbstickButton.isPressed) bits |= 1u << 10;
    if (pad.rightThumbstickButton.isPressed) bits |= 1u << 11;
    if (pad.dpad.up.isPressed) bits |= 1u << 12;
    if (pad.dpad.down.isPressed) bits |= 1u << 13;
    if (pad.dpad.left.isPressed) bits |= 1u << 14;
    if (pad.dpad.right.isPressed) bits |= 1u << 15;
    horizon_ios_gamepad_feed(bits,
                             [self shaped:pad.leftThumbstick.xAxis.value],
                             [self shaped:pad.leftThumbstick.yAxis.value],
                             [self shaped:pad.rightThumbstick.xAxis.value],
                             [self shaped:pad.rightThumbstick.yAxis.value],
                             pad.leftTrigger.value, pad.rightTrigger.value);
    [self pollMotion];
}

// The DualSense's own gyroscope, filtered like the device gyro and fed to the
// same look accumulator, so both sources turn the camera with one sensitivity.
- (void)pollMotion {
    NCLRKeymap *keymap = NCLRKeymap.shared;
    if (keymap.gyroSource != 2 || !self.dualSense) return;
    GCMotion *motion = self.controller.motion;
    if (!motion) return;
    if (!motion.sensorsActive) motion.sensorsActive = YES;
    if (!motion.hasRotationRate) return;
    GCRotationRate rate = motion.rotationRate;
    NSTimeInterval now = CACurrentMediaTime();
    NSTimeInterval elapsed = self.motionSeeded ? now - self.previousSample : 0;
    if (elapsed <= 0 || elapsed > 0.1) {
        self.previousSample = now;
        self.motionSeeded = YES;
        self.smoothYaw = self.smoothPitch = 0.0;
        return;
    }
    self.previousSample = now;
    // Yaw turns around the pad's vertical axis, pitch around the axis across
    // it; the invert switches fix any sign the player's grip expects.
    double yawRate = -rate.z;
    double pitchRate = -rate.x;
    double speed = hypot(yawRate, pitchRate);
    double alpha = fmin(0.82, 0.18 + speed * 0.22);
    self.smoothYaw += alpha * (yawRate - self.smoothYaw);
    self.smoothPitch += alpha * (pitchRate - self.smoothPitch);
    double deadzone = keymap.gyroDeadzone;
    double yaw = fabs(self.smoothYaw) < deadzone ? 0.0 : self.smoothYaw;
    double pitch = fabs(self.smoothPitch) < deadzone ? 0.0 : self.smoothPitch;
    if (yaw == 0.0 && pitch == 0.0) return;
    const double radiansToMouseUnits = 180.0 / (M_PI * 0.15);
    double scale = elapsed * keymap.gyroSensitivity * radiansToMouseUnits;
    double dx = (keymap.gyroInvertX ? -yaw : yaw) * scale;
    double dy = (keymap.gyroInvertY ? -pitch : pitch) * scale;
    const double maxStep = 24.0;
    dx = fmax(-maxStep, fmin(maxStep, dx));
    dy = fmax(-maxStep, fmin(maxStep, dy));
    horizon_ios_add_motion(dx, dy);
}

// The settings page's "试一下" button: the pad is only claimed while the
// game runs, so a test outside a game session claims it just this once.
- (void)refreshForTest {
    if (self.controller) return;
    GCController *wanted = nil;
    for (GCController *candidate in GCController.controllers) {
        if (candidate.extendedGamepad) {
            wanted = candidate;
            break;
        }
    }
    if (!wanted) return;
    self.controller = wanted;
    self.dualSense = [self isDualSense:wanted];
}

// The engine is per controller: a pad that reconnects gets a fresh one.
- (CHHapticEngine *)ensureEngine {
    if (self.engine) return self.engine;
    GCDeviceHaptics *haptics = self.controller.haptics;
    if (!haptics) return nil;
    CHHapticEngine *engine = [haptics createEngineWithLocality:GCHapticsLocalityDefault];
    if (!engine) return nil;
    engine.playsHapticsOnly = YES;
    engine.autoShutdownEnabled = YES;
    __weak typeof(self) weakSelf = self;
    engine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
        (void)reason;
        dispatch_async(dispatch_get_main_queue(), ^{
            NCLRGamepad *strongSelf = weakSelf;
            if (!strongSelf || strongSelf.engine != engine) return;
            strongSelf.engine = nil;
        });
    };
    engine.resetHandler = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            NCLRGamepad *strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf.engine startWithCompletionHandler:nil];
        });
    };
    [engine startWithCompletionHandler:^(NSError *error) {
        if (error) NCLRLog(@"gamepad haptics: %@", error);
    }];
    self.engine = engine;
    return engine;
}

// One shaped vibration step, played with the DualSense's full haptic range:
// a transient gives the attack its click, a continuous event carries the body
// with the player's intensity and fineness settings. `strong` drives the
// low-frequency handle, `weak` the high-frequency one, `kind` the envelope.
- (void)playHapticKind:(int)kind strong:(float)strong weak:(float)weak
                millis:(uint32_t)millis extra:(float)extra {
    NCLRKeymap *keymap = NCLRKeymap.shared;
    if (!keymap.gamepadEnabled || !keymap.hapticEnabled) return;
    float intensity = keymap.hapticIntensity;
    if (intensity <= 0.01f) return;
    strong = fmaxf(0.0f, fminf(1.0f, strong)) * intensity;
    weak = fmaxf(0.0f, fminf(1.0f, weak)) * intensity;
    if (strong + weak <= 0.01f) return;
    float fine = keymap.hapticSharpness;
    dispatch_async(dispatch_get_main_queue(), ^{
        CHHapticEngine *engine = [self ensureEngine];
        if (!engine) return;
        double seconds = MAX(0.01, (double)millis / 1000.0);
        float mix = weak / MAX(0.01f, strong + weak);
        float sharpness = 0.15f + mix * 0.6f + (fine - 0.5f) * 0.4f;
        sharpness = fmaxf(0.05f, fminf(1.0f, sharpness));
        float hold, decay;
        switch (kind) {
            case 1: hold = 0.35f; decay = 0.65f; break; // hurt: hold, then die
            case 2: hold = 0.20f; decay = 0.80f; break; // block: short tick
            case 3: hold = 0.15f; decay = 0.85f; break; // explosion: long roll
            case 4: hold = 0.55f; decay = 0.45f; break; // totem: swell
            default: hold = 0.25f; decay = 0.75f; break;
        }
        float peak = fmaxf(strong, weak * 0.8f);
        float bodyPeak = strong * 0.85f + weak * 0.35f;
        if (extra > 0.0f) {
            peak = fminf(1.0f, peak + extra * 0.05f);
            bodyPeak = fminf(1.0f, bodyPeak + extra * 0.06f);
        }
        CHHapticEventParameter *tapIntensity = [[CHHapticEventParameter alloc]
            initWithParameterID:CHHapticEventParameterIDHapticIntensity
            value:fminf(1.0f, peak * 0.85f)]];
        CHHapticEventParameter *tapSharpness = [[CHHapticEventParameter alloc]
            initWithParameterID:CHHapticEventParameterIDHapticSharpness
            value:fminf(1.0f, sharpness + 0.2f)]];
        CHHapticEvent *tap = [[CHHapticEvent alloc]
            initWithEventType:CHHapticEventTypeTransient
            parameters:@[tapIntensity, tapSharpness] relativeTime:0.0 duration:0.0];
        CHHapticEventParameter *bodyIntensity = [[CHHapticEventParameter alloc]
            initWithParameterID:CHHapticEventParameterIDHapticIntensity
            value:fminf(1.0f, bodyPeak)]];
        CHHapticEventParameter *bodySharpness = [[CHHapticEventParameter alloc]
            initWithParameterID:CHHapticEventParameterIDHapticSharpness
            value:sharpness]];
        CHHapticEvent *body = [[CHHapticEvent alloc]
            initWithEventType:CHHapticEventTypeContinuous
            parameters:@[bodyIntensity, bodySharpness] relativeTime:0.0 duration:seconds];
        CHHapticDynamicParameter *attack = [[CHHapticDynamicParameter alloc]
            initWithParameterID:CHHapticDynamicParameterIDHapticAttackTimeControl
            value:0.02f + (1.0f - fine) * 0.05f relativeTime:0.0]];
        CHHapticDynamicParameter *fade = [[CHHapticDynamicParameter alloc]
            initWithParameterID:CHHapticDynamicParameterIDHapticDecayTimeControl
            value:MAX(0.05, seconds * decay) relativeTime:seconds * hold]];
        CHHapticDynamicParameter *release = [[CHHapticDynamicParameter alloc]
            initWithParameterID:CHHapticDynamicParameterIDHapticReleaseTimeControl
            value:0.05 relativeTime:MAX(0.0, seconds - 0.05)]];
        NSError *error = nil;
        CHHapticPattern *pattern = [[CHHapticPattern alloc]
            initWithEvents:@[tap, body] parameters:@[attack, fade, release] error:&error];
        if (error || !pattern) {
            NCLRLog(@"gamepad haptic pattern: %@", error);
            return;
        }
        id<CHHapticPatternPlayer> player = [engine createPlayerWithPattern:pattern error:&error];
        if (error || !player) {
            NCLRLog(@"gamepad haptic player: %@", error);
            return;
        }
        [player startAtTime:CHHapticTimeImmediate error:&error];
        if (error) NCLRLog(@"gamepad haptic play: %@", error);
    });
}
@end

// The C bridge the engine calls with each shaped vibration step.
static void NCLRHapticBridge(int kind, float strong, float weak, uint32_t millis, float extra) {
    [NCLRGamepad.shared playHapticKind:kind strong:strong weak:weak millis:millis extra:extra];
}

// Whether a gamepad is playing right now, for the hardware-input hint that
// hides the on-screen touch controls.
static BOOL NCLRGamepadAttached(void) {
    return NCLRGamepad.shared.attached;
}
#pragma mark - Store

@interface NCLRStore : NSObject
@property (nonatomic, strong) NSMutableArray<NCLRVersion *> *versions;
@property (nonatomic, strong) NSMutableArray<NCLRMod *> *mods;
@property (nonatomic, copy) NSString *selectedVersion;
@property (nonatomic, copy) NSString *clientId;
+ (instancetype)shared;
- (void)save;
- (NCLRVersion *)selected;
- (void)selectVersion:(NCLRVersion *)version;
- (NCLRVersion *)addVersionNamed:(NSString *)name game:(NSString *)game loader:(NSString *)loader;
- (void)deleteVersion:(NCLRVersion *)version;
- (void)reloadMods;
- (void)migrateLegacyMods;
- (BOOL)importModAtURL:(NSURL *)url error:(NSString **)error;
- (void)deleteMod:(NCLRMod *)mod;
- (void)setMod:(NCLRMod *)mod enabled:(BOOL)enabled;
- (NSString *)versionsDirectory;
- (NSString *)modsDirectory;
- (NSString *)configPath;
@end

@implementation NCLRStore
+ (instancetype)shared {
    static NCLRStore *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ store = [[NCLRStore alloc] init]; });
    return store;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _versions = [NSMutableArray array];
        _mods = [NSMutableArray array];
        [self load];
    }
    return self;
}

- (NSString *)versionsDirectory {
    NSString *path = [NCLRDocuments() stringByAppendingPathComponent:@"versions"];
    NCLRCreateDirectory(path);
    return path;
}

- (NSString *)modsDirectory {
    // Horizon reads content mods from `horizon-mods`, not the old `mods`
    // folder. Keep the launcher's import destination in sync with the engine.
    NSString *path = [NCLRDocuments() stringByAppendingPathComponent:@"horizon-mods"];
    NCLRCreateDirectory(path);
    return path;
}

- (NSString *)configPath {
    return [NCLRDocuments() stringByAppendingPathComponent:@"nclr-launcher.json"];
}

- (void)load {
    NSString *savedClientId = [[NSUserDefaults standardUserDefaults] stringForKey:kNCLRClientKey];
    self.clientId = savedClientId.length > 0 ? savedClientId : kNCLRDefaultClientID;
    NSData *data = [NSData dataWithContentsOfFile:self.configPath];
    NSDictionary *json = nil;
    if (data.length > 0) {
        json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    }
    if ([json isKindOfClass:[NSDictionary class]]) {
        for (NSDictionary *item in json[@"versions"] ?: @[]) {
            if ([item isKindOfClass:[NSDictionary class]]) {
                [self.versions addObject:[NCLRVersion fromDictionary:item]];
            }
        }
        self.selectedVersion = NCLRString(json[@"selectedVersion"]) ?: @"";
    }
    // 繁花梦 iOS 端只使用 Minecraft 26.3：忽略旧配置里的其它版本，
    // 避免版本列表和资源目录出现两套互不相干的数据。
    [self.versions removeAllObjects];
    NCLRVersion *fixed = [[NCLRVersion alloc] init];
    fixed.identifier = @"26.3";
    fixed.name = @"Minecraft 26.3";
    fixed.gameVersion = @"26.3";
    fixed.loader = @"Vanilla";
    fixed.installed = [[NSFileManager defaultManager] fileExistsAtPath:
        [[NCLRDocuments() stringByAppendingPathComponent:@"horizon-client/26.3"]
            stringByAppendingPathComponent:@"horizon-resources.json"]];
    [self.versions addObject:fixed];
    self.selectedVersion = fixed.identifier;
    [self save];
    [self migrateLegacyMods];
    [self reloadMods];
}

- (void)save {
    NSMutableArray *items = [NSMutableArray array];
    for (NCLRVersion *version in self.versions) {
        [items addObject:[version dictionary]];
    }
    NSDictionary *json = @{
        @"versions" : items,
        @"selectedVersion" : self.selectedVersion ?: @"",
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:json options:NSJSONWritingPrettyPrinted error:nil];
    [data writeToFile:self.configPath atomically:YES];
    [[NSUserDefaults standardUserDefaults] setObject:self.clientId ?: @"" forKey:kNCLRClientKey];
}

- (NCLRVersion *)selected {
    for (NCLRVersion *version in self.versions) {
        if ([version.identifier isEqualToString:self.selectedVersion]) {
            return version;
        }
    }
    return self.versions.firstObject;
}

- (void)selectVersion:(NCLRVersion *)version {
    self.selectedVersion = version.identifier;
    [self save];
}

- (NCLRVersion *)addVersionNamed:(NSString *)name game:(NSString *)game loader:(NSString *)loader {
    // 繁花梦只允许 26.3，一处固定版本，避免再创建其它配置。
    (void)name; (void)game; (void)loader;
    return self.versions.firstObject;
}

- (void)deleteVersion:(NCLRVersion *)version {
    (void)version;
}

- (void)migrateLegacyMods {
    NSString *legacy = [NCLRDocuments() stringByAppendingPathComponent:@"mods"];
    NSArray<NSString *> *files = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:legacy error:nil];
    for (NSString *file in files) {
        if (![file.pathExtension.lowercaseString isEqualToString:@"hmod"]) {
            continue;
        }
        NSString *destination = [self.modsDirectory stringByAppendingPathComponent:file];
        if (![[NSFileManager defaultManager] fileExistsAtPath:destination]) {
            [[NSFileManager defaultManager] copyItemAtPath:[legacy stringByAppendingPathComponent:file]
                                                    toPath:destination error:nil];
        }
    }
}

- (void)reloadMods {
    [self.mods removeAllObjects];
    NSArray<NSString *> *files = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:self.modsDirectory error:nil];
    NSDictionary *enabled = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"NCLRModsEnabled"] ?: @{};
    NSDictionary *switches = NCLRReadModSwitches();
    for (NSString *file in files) {
        NSString *extension = file.pathExtension.lowercaseString;
        if (![extension isEqualToString:@"hmod"]) {
            continue;
        }
        NSString *path = [self.modsDirectory stringByAppendingPathComponent:file];
        NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
        NCLRMod *mod = [[NCLRMod alloc] init];
        mod.name = file;
        mod.path = path;
        mod.size = [attributes[NSFileSize] unsignedLongLongValue];
        mod.identifier = NCLRModIdentifier(path) ?: file.stringByDeletingPathExtension;
        NSNumber *gameSwitch = switches[mod.identifier];
        mod.enabled = gameSwitch != nil ? gameSwitch.boolValue : [enabled[file] boolValue];
        [self.mods addObject:mod];
    }
    [self.mods sortUsingComparator:^NSComparisonResult(NCLRMod *a, NCLRMod *b) {
        return [a.name localizedCaseInsensitiveCompare:b.name];
    }];
}

- (BOOL)importModAtURL:(NSURL *)url error:(NSString **)error {
    if (![url.pathExtension.lowercaseString isEqualToString:@"hmod"]) {
        if (error) {
            *error = @"Horizon 只加载 .hmod 模组；Java .jar 需要先用 horizon-port-pack 移植。";
        }
        return NO;
    }
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSString *destination = [self.modsDirectory stringByAppendingPathComponent:url.lastPathComponent];
    // 从 Files 里选 App 自己 horizon-mods 里的文件时，源和目标是同一个路径：
    // 先删目标再复制等于把源删了，复制必然失败，模组还会凭空消失。这种情况
    // 就当已经导入过，直接刷新并启用。
    NSString *sourcePath = url.path.stringByStandardizingPath;
    NSString *destinationPath = destination.stringByStandardizingPath;
    if (sourcePath != nil && [sourcePath isEqualToString:destinationPath]) {
        if (scoped) {
            [url stopAccessingSecurityScopedResource];
        }
        [self reloadMods];
        for (NCLRMod *mod in self.mods) {
            if ([mod.name isEqualToString:url.lastPathComponent]) {
                [self setMod:mod enabled:YES];
                break;
            }
        }
        return YES;
    }
    [[NSFileManager defaultManager] removeItemAtPath:destination error:nil];
    NSError *copyError = nil;
    BOOL ok = [[NSFileManager defaultManager] copyItemAtURL:url toURL:[NSURL fileURLWithPath:destination]
                                                       error:&copyError];
    if (scoped) {
        [url stopAccessingSecurityScopedResource];
    }
    if (!ok && error) {
        *error = copyError.localizedDescription ?: @"无法导入模组";
    }
    if (ok) {
        [self reloadMods];
        for (NCLRMod *mod in self.mods) {
            if ([mod.name isEqualToString:url.lastPathComponent]) {
                [self setMod:mod enabled:YES];
                break;
            }
        }
    }
    return ok;
}

- (void)deleteMod:(NCLRMod *)mod {
    NCLRWriteModSwitch(mod.identifier, NO, YES);
    [[NSFileManager defaultManager] removeItemAtPath:mod.path error:nil];
    [self reloadMods];
}

- (void)setMod:(NCLRMod *)mod enabled:(BOOL)enabled {
    NSMutableDictionary *values = [[[NSUserDefaults standardUserDefaults]
        dictionaryForKey:@"NCLRModsEnabled"] mutableCopy] ?: [NSMutableDictionary dictionary];
    values[mod.name] = @(enabled);
    [[NSUserDefaults standardUserDefaults] setObject:values forKey:@"NCLRModsEnabled"];
    NCLRWriteModSwitch(mod.identifier, enabled, NO);
    mod.enabled = enabled;
}
@end

#pragma mark - Auth

static NSString *NCLRTextureCache(NSString *uuid, NSString *filename) {
    if (uuid.length != 32 ||
        [uuid rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:
            @"0123456789abcdefABCDEF"] invertedSet]].location != NSNotFound) return nil;
    NSString *directory = NSTemporaryDirectory();
    return [directory stringByAppendingPathComponent:[NSString stringWithFormat:@"nclr-%@-%@", uuid, filename]];
}

static NSDictionary *NCLRReadAppearance(NSString *uuid) {
    if (uuid.length == 0) return nil;
    NSData *data = [NSData dataWithContentsOfFile:[NCLRDocuments() stringByAppendingPathComponent:@".nclr-appearance.json"]];
    id profile = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return [profile isKindOfClass:NSDictionary.class] && [profile[@"id"] isEqualToString:uuid] ? profile : nil;
}

static void NCLRSaveAppearance(NSDictionary *profile) {
    NSDictionary *appearance = @{
        @"id": profile[@"id"], @"skins": profile[@"skins"] ?: @[], @"capes": profile[@"capes"] ?: @[]
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:appearance options:0 error:nil];
    [data writeToFile:[NCLRDocuments() stringByAppendingPathComponent:@".nclr-appearance.json"] atomically:YES];
}

static NSDictionary *NCLRActiveTexture(NSDictionary *profile, NSString *key) {
    id values = profile[key];
    if (![values isKindOfClass:NSArray.class]) return nil;
    for (id entry in values) {
        if ([entry isKindOfClass:NSDictionary.class] && [entry[@"state"] isEqual:@"ACTIVE"]) return entry;
    }
    return nil;
}

#pragma mark - Skin library

// Skins the player imported, beside the game in `Documents/skins`, with the
// chosen one in `index.json`. Applying one requires a Microsoft account and
// uploads it to Microsoft; the engine also reads the cached texture at launch.
static NSString *NCLRSkinsDirectory(void) {
    NSString *directory = [NCLRDocuments() stringByAppendingPathComponent:@"skins"];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return directory;
}

static NSString *NCLRSkinIndexPath(void) {
    return [NCLRSkinsDirectory() stringByAppendingPathComponent:@"index.json"];
}

static NSMutableDictionary *NCLRSkinIndex(void) {
    NSData *data = [NSData dataWithContentsOfFile:NCLRSkinIndexPath()];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if ([json isKindOfClass:NSDictionary.class] && [json[@"skins"] isKindOfClass:NSArray.class]) {
        return [NSMutableDictionary dictionaryWithDictionary:@{
            @"skins": [json[@"skins"] mutableCopy] ?: [NSMutableArray array],
            @"active": NCLRString(json[@"active"]) ?: @"",
        }];
    }
    return [NSMutableDictionary dictionaryWithDictionary:
        @{ @"skins": [NSMutableArray array], @"active": @"" }];
}

static void NCLRSaveSkinIndex(NSDictionary *index) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:index options:0 error:nil];
    [data writeToFile:NCLRSkinIndexPath() atomically:YES];
}

static NSArray<NSDictionary *> *NCLRSkins(void) {
    return NCLRSkinIndex()[@"skins"] ?: @[];
}

static NSDictionary *NCLRSkinWithId(NSString *identifier) {
    if (identifier.length == 0) return nil;
    for (NSDictionary *skin in NCLRSkins()) {
        if ([NCLRString(skin[@"id"]) isEqualToString:identifier]) return skin;
    }
    return nil;
}

static NSDictionary *NCLRActiveSkin(void) {
    NSDictionary *skin = NCLRSkinWithId(NCLRString(NCLRSkinIndex()[@"active"]) ?: @"");
    return skin ?: NCLRSkins().firstObject;
}

static NSString *NCLRSkinPath(NSDictionary *skin) {
    NSString *file = NCLRString(skin[@"file"]);
    if (file.length == 0) file = NCLRString(skin[@"id"]);
    if (file.length == 0) return nil;
    return [NCLRSkinsDirectory() stringByAppendingPathComponent:file];
}

static BOOL NCLRSkinIsSlim(NSDictionary *skin) {
    return [NCLRString(skin[@"variant"]).lowercaseString isEqualToString:@"slim"];
}

static BOOL NCLRSkinPngIsValid(NSData *data) {
    UIImage *image = data ? [UIImage imageWithData:data] : nil;
    CGImageRef cg = image.CGImage;
    if (!cg) return NO;
    size_t width = CGImageGetWidth(cg);
    size_t height = CGImageGetHeight(cg);
    return width == 64 && (height == 64 || height == 32);
}

static UIImage *NCLRSkinHeadImage(UIImage *skin) {
    CGImageRef cg = skin.CGImage;
    if (!cg) return nil;
    CGFloat unit = CGImageGetWidth(cg) / 64.0;
    CGRect rect = CGRectMake(8.0 * unit, 8.0 * unit, 8.0 * unit, 8.0 * unit);
    CGImageRef head = CGImageCreateWithImageInRect(cg, rect);
    if (!head) return nil;
    UIImage *image = [UIImage imageWithCGImage:head];
    CGImageRelease(head);
    return image;
}

static void NCLRSetActiveSkin(NSString *identifier) {
    NSMutableDictionary *index = NCLRSkinIndex();
    index[@"active"] = identifier ?: @"";
    NCLRSaveSkinIndex(index);
}

static BOOL NCLRUpdateSkinVariant(NSString *identifier, BOOL slim) {
    NSMutableDictionary *index = NCLRSkinIndex();
    NSMutableArray *skins = index[@"skins"];
    for (NSInteger position = 0; position < (NSInteger)skins.count; position++) {
        if (![NCLRString(skins[position][@"id"]) isEqualToString:identifier]) continue;
        NSMutableDictionary *skin = [skins[position] mutableCopy];
        skin[@"variant"] = slim ? @"slim" : @"classic";
        skins[position] = skin;
        index[@"skins"] = skins;
        NCLRSaveSkinIndex(index);
        return YES;
    }
    return NO;
}

static void NCLRCacheSkinForPremium(NSString *uuid, NSDictionary *skin) {
    if (uuid.length != 32) return;
    NSString *source = NCLRSkinPath(skin);
    NSString *cache = NCLRTextureCache(uuid, @"skin.png");
    if (source.length && cache.length) {
        [[NSFileManager defaultManager] removeItemAtPath:cache error:nil];
        [[NSFileManager defaultManager] copyItemAtPath:source toPath:cache error:nil];
    }
    NSMutableDictionary *appearance = [NCLRReadAppearance(uuid) mutableCopy]
        ?: [NSMutableDictionary dictionaryWithDictionary:
            @{ @"id": uuid, @"skins": @[], @"capes": @[] }];
    appearance[@"skins"] = @[@{
        @"state": @"ACTIVE",
        @"variant": NCLRSkinIsSlim(skin) ? @"slim" : @"classic",
        @"url": @"",
    }];
    NCLRSaveAppearance(appearance);
}

static NSData *NCLRSkinMultipartBody(NSString *boundary, NSString *variant, NSData *png) {
    NSMutableData *body = [NSMutableData data];
    [body appendData:[[NSString stringWithFormat:
        @"--%@\r\nContent-Disposition: form-data; name=\"variant\"\r\n\r\n%@\r\n",
        boundary, variant] dataUsingEncoding:NSUTF8StringEncoding]];
    [body appendData:[[NSString stringWithFormat:
        @"--%@\r\nContent-Disposition: form-data; name=\"file\"; filename=\"skin.png\"\r\nContent-Type: image/png\r\n\r\n",
        boundary] dataUsingEncoding:NSUTF8StringEncoding]];
    [body appendData:png];
    [body appendData:[[NSString stringWithFormat:@"\r\n--%@--\r\n", boundary]
        dataUsingEncoding:NSUTF8StringEncoding]];
    return body;
}

static void NCLRFetchTexture(NSDictionary *entry, void (^completion)(UIImage *)) {
    NSString *source = NCLRString(entry[@"url"]);
    NSURLComponents *parts = source ? [NSURLComponents componentsWithString:source] : nil;
    if (![parts.host.lowercaseString isEqualToString:@"textures.minecraft.net"] ||
        ![parts.path hasPrefix:@"/texture/"] || parts.user || parts.password || parts.port) {
        completion(nil);
        return;
    }
    parts.scheme = @"https";
    NSURLRequest *request = [NSURLRequest requestWithURL:parts.URL
        cachePolicy:NSURLRequestReturnCacheDataElseLoad timeoutInterval:12];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        UIImage *texture = !error && [(NSHTTPURLResponse *)response statusCode] == 200 && data.length < 1024 * 1024
            ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(texture); });
    }] resume];
}

typedef void (^NCLRAuthCompletion)(NSString *token, NSString *name, NSString *error);

@interface NCLRAuth : NSObject <ASWebAuthenticationPresentationContextProviding>
+ (instancetype)shared;
- (void)startWithBrowserClientId:(NSString *)clientId
                       presenter:(UIViewController *)presenter
                      completion:(NCLRAuthCompletion)completion;
- (void)startWithClientId:(NSString *)clientId
                presenter:(UIViewController *)presenter
               completion:(NCLRAuthCompletion)completion;
- (void)logout;
- (void)fetchProfileWithToken:(NSString *)token completion:(NCLRAuthCompletion)completion;
- (void)refreshAppearance:(void (^)(NSDictionary *profile))completion;
- (void)ensureValidTokenWithCompletion:(void (^)(NSString *token, NSString *error))completion;
- (void)setCape:(NSString *)capeId completion:(void (^)(NSString *error))completion;
- (void)uploadSkinData:(NSData *)png
               variant:(NSString *)variant
            completion:(void (^)(NSString *error))completion;
@property (nonatomic, copy) NSString *token;
@property (nonatomic, copy) NSString *refreshToken;
@property (nonatomic, copy) NSString *pendingRefreshToken;
@property (nonatomic, copy) NSString *clientId;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *avatarURL;
@property (nonatomic, copy) NSString *uuid;
@property (nonatomic, strong) ASWebAuthenticationSession *session;
@property (nonatomic, weak) UIViewController *presenter;
@property (nonatomic, strong) SFSafariViewController *authSafari;
@property (nonatomic, copy) void (^progressHandler)(CGFloat fraction, NSString *status);
@end

@implementation NCLRAuth
+ (instancetype)shared {
    static NCLRAuth *auth;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ auth = [[NCLRAuth alloc] init]; });
    return auth;
}

- (void)reportProgress:(CGFloat)fraction status:(NSString *)status {
    void (^handler)(CGFloat, NSString *) = self.progressHandler;
    if (!handler) return;
    dispatch_async(dispatch_get_main_queue(), ^{ handler(fraction, status); });
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _token = NCLRKeychainRead();
        _refreshToken = NCLRKeychainReadAccount(kNCLRRefreshAccount);
        _clientId = [[NSUserDefaults standardUserDefaults] stringForKey:kNCLRAuthClientKey];
        _name = [[NSUserDefaults standardUserDefaults] stringForKey:kNCLRAccountNameKey];
        if (_token.length > 0) {
            _uuid = [[NSUserDefaults standardUserDefaults] stringForKey:kNCLRAccountUUIDKey];
            _avatarURL = NCLRAvatarURLForName(_name);
        } else {
            // 繁花梦启动器只接受 Microsoft 正版账号，不再读取或保留离线档案。
            _name = nil;
            _uuid = nil;
            _avatarURL = nil;
        }
    }
    return self;
}

- (void)logout {
    self.token = nil;
    self.refreshToken = nil;
    self.pendingRefreshToken = nil;
    self.name = nil;
    self.uuid = nil;
    self.avatarURL = nil;
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kNCLRAccountUUIDKey];
    NCLRKeychainWrite(nil);
    NCLRKeychainWriteAccount(kNCLRRefreshAccount, nil);
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kNCLRAccountNameKey];
    [NSFileManager.defaultManager removeItemAtPath:
        [NCLRDocuments() stringByAppendingPathComponent:@".nclr-appearance.json"] error:nil];
    unsetenv("HORIZON_SESSION_FILE");
    [NSFileManager.defaultManager removeItemAtPath:
        [NCLRDocuments() stringByAppendingPathComponent:@".nclr-session.json"] error:nil];
}

- (void)fail:(NSString *)message presenter:(UIViewController *)presenter completion:(NCLRAuthCompletion)completion {
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(nil, nil, message ?: @"登录失败");
    });
    (void)presenter;
}

- (void)postForm:(NSString *)urlString
           body:(NSString *)body
     completion:(void (^)(NSDictionary *json, NSString *error))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error) {
                completion(nil, error.localizedDescription);
                return;
            }
            NSDictionary *json = data.length > 0
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if (![json isKindOfClass:[NSDictionary class]]) {
                completion(nil, @"登录服务器返回了无法解析的响应");
                return;
            }
            completion(json, nil);
        }] resume];
}

- (void)postJSON:(NSString *)urlString
            body:(NSDictionary *)body
         headers:(NSDictionary<NSString *, NSString *> *)headers
      completion:(void (^)(NSDictionary *json, NSInteger status, NSString *error))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    for (NSString *key in headers) {
        [request setValue:headers[key] forHTTPHeaderField:key];
    }
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error) {
                completion(nil, 0, error.localizedDescription);
                return;
            }
            NSInteger status = [(NSHTTPURLResponse *)response statusCode];
            NSDictionary *json = data.length > 0
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if (![json isKindOfClass:[NSDictionary class]]) {
                json = @{};
            }
            completion(json, status, nil);
        }] resume];
}

- (ASPresentationAnchor)presentationAnchorForWebAuthenticationSession:
    (ASWebAuthenticationSession *)session {
    return self.presenter.view.window ?: UIWindow.new;
}

- (void)startWithBrowserClientId:(NSString *)clientId
                       presenter:(UIViewController *)presenter
                      completion:(NCLRAuthCompletion)completion {
    if (clientId.length == 0) {
        completion(nil, nil, @"未配置 Azure Client ID");
        return;
    }
    self.presenter = presenter;
    self.clientId = clientId;
    [self reportProgress:0.08 status:@"正在打开 Microsoft 登录页…"];
    unsigned char random[48];
    arc4random_buf(random, sizeof(random));
    NSData *randomData = [NSData dataWithBytes:random length:sizeof(random)];
    NSString *verifier = [randomData base64EncodedStringWithOptions:0];
    verifier = [verifier stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    verifier = [verifier stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    verifier = [verifier stringByReplacingOccurrencesOfString:@"=" withString:@""];

    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(verifier.UTF8String, (CC_LONG)strlen(verifier.UTF8String), digest);
    NSData *digestData = [NSData dataWithBytes:digest length:sizeof(digest)];
    NSString *challenge = [digestData base64EncodedStringWithOptions:0];
    challenge = [challenge stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    challenge = [challenge stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    challenge = [challenge stringByReplacingOccurrencesOfString:@"=" withString:@""];

    NSURLComponents *components = [NSURLComponents componentsWithString:
        @"https://login.microsoftonline.com/consumers/oauth2/v2.0/authorize"];
    components.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"client_id" value:clientId],
        [NSURLQueryItem queryItemWithName:@"response_type" value:@"code"],
        [NSURLQueryItem queryItemWithName:@"redirect_uri" value:@"nclr://auth"],
        [NSURLQueryItem queryItemWithName:@"scope" value:@"offline_access XboxLive.signin"],
        [NSURLQueryItem queryItemWithName:@"code_challenge" value:challenge],
        [NSURLQueryItem queryItemWithName:@"code_challenge_method" value:@"S256"],
        [NSURLQueryItem queryItemWithName:@"prompt" value:@"select_account"],
    ];
    __weak typeof(self) weakSelf = self;
    ASWebAuthenticationSession *session = [[ASWebAuthenticationSession alloc]
        initWithURL:components.URL
        callbackURLScheme:@"nclr"
        completionHandler:^(NSURL *callbackURL, NSError *error) {
            if (error != nil || callbackURL == nil) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(nil, nil, error.localizedDescription ?: @"登录已取消");
                });
                return;
            }
            NSURLComponents *result = [NSURLComponents componentsWithURL:callbackURL
                                                 resolvingAgainstBaseURL:NO];
            NSMutableDictionary *query = [NSMutableDictionary dictionary];
            for (NSURLQueryItem *item in result.queryItems) {
                if (item.name.length > 0 && item.value.length > 0) query[item.name] = item.value;
            }
            NSString *code = query[@"code"];
            NSString *oauthError = query[@"error_description"] ?: query[@"error"];
            if (code.length == 0) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(nil, nil, oauthError ?: @"登录页没有返回授权码");
                });
                return;
            }
            NSString *body = [NSString stringWithFormat:
                @"grant_type=authorization_code&client_id=%@&code=%@&redirect_uri=%@&code_verifier=%@&scope=%@",
                clientId, code, @"nclr%3A%2F%2Fauth", verifier,
                @"offline_access%20XboxLive.signin"];
            [weakSelf reportProgress:0.35 status:@"已获取授权，正在换取令牌…"];
            [weakSelf postForm:@"https://login.microsoftonline.com/consumers/oauth2/v2.0/token"
                        body:body
                  completion:^(NSDictionary *json, NSString *tokenError) {
                NSString *access = NCLRString(json[@"access_token"]);
                if (tokenError || access.length == 0) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        completion(nil, nil, tokenError ?: NCLRString(json[@"error_description"]) ?: @"授权码换取令牌失败");
                    });
                    return;
                }
                NSString *refresh = NCLRString(json[@"refresh_token"]);
                if (refresh.length > 0) weakSelf.pendingRefreshToken = refresh;
                [weakSelf exchangeMicrosoftToken:access completion:completion];
            }];
        }];
    session.presentationContextProvider = self;
    session.prefersEphemeralWebBrowserSession = NO;
    self.session = session;
    if (![session start]) {
        completion(nil, nil, @"无法启动系统登录浏览器");
    }
}

- (void)startWithClientId:(NSString *)clientId
                presenter:(UIViewController *)presenter
               completion:(NCLRAuthCompletion)completion {
    if (clientId.length == 0) {
        completion(nil, nil, @"请先配置 Azure Client ID");
        return;
    }
    self.clientId = clientId;
    __weak typeof(self) weakSelf = self;
    NSString *body = [NSString stringWithFormat:
        @"client_id=%@&scope=%@",
        clientId,
        @"offline_access%20XboxLive.signin"];
    [self postForm:@"https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode"
             body:body
       completion:^(NSDictionary *json, NSString *error) {
        if (error || json[@"error"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, nil, error ?: NCLRString(json[@"error_description"]) ?: @"无法开始登录");
            });
            return;
        }
        NSString *deviceCode = NCLRString(json[@"device_code"]);
        NSString *userCode = NCLRString(json[@"user_code"]);
        NSString *verification = NCLRString(json[@"verification_uri"]) ?:
            NCLRString(json[@"verification_url"]);
        NSInteger interval = [json[@"interval"] integerValue];
        if (deviceCode.length == 0 || userCode.length == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, nil, @"设备码响应不完整");
            });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"使用 Microsoft 登录"
                                 message:[NSString stringWithFormat:
                                    @"在浏览器打开登录页，输入代码：\n\n%@", userCode]
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"复制代码" style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    UIPasteboard.generalPasteboard.string = userCode;
                }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"打开系统登录页" style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    UIPasteboard.generalPasteboard.string = userCode;
                    NSURL *url = verification.length > 0 ? [NSURL URLWithString:verification] : nil;
                    [alert dismissViewControllerAnimated:YES completion:^{
                        if (url != nil) {
                            SFSafariViewController *safari = [[SFSafariViewController alloc] initWithURL:url];
                            weakSelf.authSafari = safari;
                            [presenter presentViewController:safari animated:YES completion:nil];
                        }
                        [weakSelf pollWithClientId:clientId
                                        deviceCode:deviceCode
                                          interval:MAX(interval, 5)
                                         presenter:presenter
                                        completion:completion];
                    }];
                }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
            [presenter presentViewController:alert animated:YES completion:nil];
        });
    }];
}

- (void)pollWithClientId:(NSString *)clientId
              deviceCode:(NSString *)deviceCode
                interval:(NSInteger)interval
               presenter:(UIViewController *)presenter
              completion:(NCLRAuthCompletion)completion {
    __weak typeof(self) weakSelf = self;
    NSString *body = [NSString stringWithFormat:
        @"grant_type=urn:ietf:params:oauth:grant-type:device_code&client_id=%@&device_code=%@",
        clientId, deviceCode];
    [self postForm:@"https://login.microsoftonline.com/consumers/oauth2/v2.0/token"
             body:body
       completion:^(NSDictionary *json, NSString *error) {
        if (error) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, nil, error); });
            return;
        }
        NSString *accessToken = NCLRString(json[@"access_token"]);
        if (accessToken.length > 0) {
            NSString *refresh = NCLRString(json[@"refresh_token"]);
            if (refresh.length > 0) weakSelf.pendingRefreshToken = refresh;
            [weakSelf exchangeMicrosoftToken:accessToken completion:completion];
            return;
        }
        NSString *code = NCLRString(json[@"error"]);
        if ([code isEqualToString:@"authorization_pending"]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval * NSEC_PER_SEC),
                           dispatch_get_main_queue(), ^{
                [weakSelf pollWithClientId:clientId deviceCode:deviceCode
                                  interval:interval presenter:presenter completion:completion];
            });
            return;
        }
        if ([code isEqualToString:@"slow_down"]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(interval + 5) * NSEC_PER_SEC),
                           dispatch_get_main_queue(), ^{
                [weakSelf pollWithClientId:clientId deviceCode:deviceCode
                                  interval:interval + 5 presenter:presenter completion:completion];
            });
            return;
        }
        NSString *message = NCLRString(json[@"error_description"]) ?: code ?: @"登录未完成";
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, nil, message); });
    }];
}

- (void)exchangeMicrosoftToken:(NSString *)microsoftToken completion:(NCLRAuthCompletion)completion {
    NSDictionary *xblBody = @{
        @"Properties" : @{
            @"AuthMethod" : @"RPS",
            @"SiteName" : @"user.auth.xboxlive.com",
            @"RpsTicket" : [NSString stringWithFormat:@"d=%@", microsoftToken],
        },
        @"RelyingParty" : @"http://auth.xboxlive.com",
        @"TokenType" : @"JWT",
    };
    __weak typeof(self) weakSelf = self;
    [self reportProgress:0.55 status:@"正在验证 Xbox Live…"];
    [self postJSON:@"https://user.auth.xboxlive.com/user/authenticate"
              body:xblBody headers:@{} completion:^(NSDictionary *xbl, NSInteger status, NSString *error) {
        NSString *xblToken = NCLRString(xbl[@"Token"]);
        NSArray *xui = xbl[@"DisplayClaims"][@"xui"];
        NSString *uhs = xui.count > 0 ? NCLRString(xui.firstObject[@"uhs"]) : nil;
        if (error || xblToken.length == 0 || uhs.length == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, nil, error ?: @"Xbox Live 认证失败");
            });
            return;
        }
        NSDictionary *xstsBody = @{
            @"Properties" : @{@"SandboxId" : @"RETAIL", @"UserTokens" : @[xblToken]},
            @"RelyingParty" : @"rp://api.minecraftservices.com/",
            @"TokenType" : @"JWT",
        };
        [weakSelf reportProgress:0.7 status:@"正在验证 XSTS…"];
        [weakSelf postJSON:@"https://xsts.auth.xboxlive.com/xsts/authorize"
                      body:xstsBody headers:@{} completion:^(NSDictionary *xsts, NSInteger xstsStatus, NSString *xstsError) {
            NSString *xstsToken = NCLRString(xsts[@"Token"]);
            if (xstsError || xstsToken.length == 0) {
                NSString *message = xstsError ?: NCLRString(xsts[@"Message"]) ?:
                    @"XSTS 认证失败（账号可能没有 Minecraft: Java Edition）";
                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, nil, message); });
                return;
            }
            NSDictionary *mcBody = @{
                @"identityToken" : [NSString stringWithFormat:@"XBL3.0 x=%@;%@", uhs, xstsToken],
            };
            [weakSelf reportProgress:0.85 status:@"正在登录 Minecraft…"];
            [weakSelf postJSON:@"https://api.minecraftservices.com/authentication/login_with_xbox"
                          body:mcBody headers:@{} completion:^(NSDictionary *mc, NSInteger mcStatus, NSString *mcError) {
                NSString *mcToken = NCLRString(mc[@"access_token"]);
                if (mcError || mcToken.length == 0) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        completion(nil, nil, mcError ?: @"无法换取 Minecraft token");
                    });
                    return;
                }
                [weakSelf fetchProfileWithToken:mcToken completion:completion];
            }];
        }];
    }];
}

- (void)refreshAppearance:(void (^)(NSDictionary *))completion {
    NSString *uuid = self.uuid;
    NSString *token = self.token;
    if (!uuid.length || !token.length || NCLRTokenExpired(token)) return;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://api.minecraftservices.com/minecraft/profile"]];
    request.timeoutInterval = 10.0;
    [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        id profile = !error && [(NSHTTPURLResponse *)response statusCode] == 200 && data
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self.uuid isEqualToString:uuid] || ![self.token isEqualToString:token]) return;
            if (![profile isKindOfClass:NSDictionary.class] || ![profile[@"id"] isEqualToString:uuid]) return;
            NCLRSaveAppearance(profile);
            completion(profile);
        });
    }] resume];
}

- (void)ensureValidTokenWithCompletion:(void (^)(NSString *token, NSString *error))completion {
    if (completion == nil) return;
    NSString *token = self.token;
    if (token.length > 0 && !NCLRTokenExpired(token)) {
        completion(token, nil);
        return;
    }
    if (self.refreshToken.length == 0) {
        completion(nil, @"正版登录已过期，请到个人主页重新登录");
        return;
    }
    // 和 Win 版 EnsureValidAsync 一样，用 refresh_token 重新走微软 → Xbox → Minecraft。
    NSString *clientId = self.clientId.length > 0 ? self.clientId : kNCLRDefaultClientID;
    NSString *body = [NSString stringWithFormat:
        @"client_id=%@&grant_type=refresh_token&refresh_token=%@&scope=%@",
        FHMURLQueryValue(clientId), FHMURLQueryValue(self.refreshToken),
        @"offline_access%20XboxLive.signin"];
    __weak typeof(self) weakSelf = self;
    [self postForm:@"https://login.microsoftonline.com/consumers/oauth2/v2.0/token"
             body:body
       completion:^(NSDictionary *json, NSString *error) {
        NCLRAuth *auth = weakSelf;
        if (auth == nil) return;
        NSString *access = NCLRString(json[@"access_token"]);
        if (error.length > 0 || access.length == 0) {
            NSString *code = NCLRString(json[@"error"]);
            BOOL dead = [code isEqualToString:@"invalid_grant"] ||
                [code isEqualToString:@"invalid_client"] ||
                [code isEqualToString:@"interaction_required"] ||
                [code isEqualToString:@"consent_required"];
            if (dead) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [auth logout];
                    [[NSNotificationCenter defaultCenter]
                        postNotificationName:NCLRAvatarUpdatedNotification object:auth];
                    completion(nil, @"正版登录已过期，请到个人主页重新登录");
                });
                return;
            }
            NSString *message = error.length > 0
                ? [NSString stringWithFormat:@"无法续期正版登录：%@", error]
                : (NCLRString(json[@"error_description"]) ?: @"无法续期正版登录，请检查网络或代理");
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, message); });
            return;
        }
        NSString *nextRefresh = NCLRString(json[@"refresh_token"]);
        auth.pendingRefreshToken = nextRefresh.length > 0 ? nextRefresh : auth.refreshToken;
        [auth exchangeMicrosoftToken:access completion:^(NSString *newToken, NSString *name, NSString *profileError) {
            if (profileError.length > 0 || newToken.length == 0) {
                completion(nil, profileError ?: @"无法读取 Minecraft 正版档案");
                return;
            }
            completion(newToken, nil);
        }];
    }];
}

/// 与 Win 版 SetCapeAsync 同口径：capeId 为空表示隐藏披风。
- (void)setCape:(NSString *)capeId completion:(void (^)(NSString *error))completion {
    if (self.token.length == 0) {
        completion(@"请先登录 Microsoft 正版账号");
        return;
    }
    NSString *target = [capeId stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    if (NCLRTokenExpired(self.token)) {
        __weak typeof(self) weakSelf = self;
        [self ensureValidTokenWithCompletion:^(NSString *token, NSString *error) {
            NCLRAuth *auth = weakSelf;
            if (auth == nil) return;
            if (error.length > 0 || token.length == 0 || NCLRTokenExpired(token)) {
                completion(error.length > 0 ? error : @"正版登录已过期，请重新登录");
                return;
            }
            [auth setCape:capeId completion:completion];
        }];
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://api.minecraftservices.com/minecraft/profile/capes/active"]];
    request.HTTPMethod = target.length > 0 ? @"PUT" : @"DELETE";
    request.timeoutInterval = 20.0;
    [request setValue:[@"Bearer " stringByAppendingString:self.token]
   forHTTPHeaderField:@"Authorization"];
    if (target.length > 0) {
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"capeId" : target}
                                                          options:0 error:nil];
    }
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [(NSHTTPURLResponse *)response statusCode];
        NSDictionary *json = data.length
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                completion(error.localizedDescription ?: @"无法连接 Minecraft 披风服务");
                return;
            }
            if (status >= 200 && status < 300) {
                // 和 Win 版一样只合并 capes，保留已缓存的 skins，避免切换披风把皮肤档案冲掉。
                NSMutableDictionary *appearance =
                    [NCLRReadAppearance(self.uuid) mutableCopy] ?: [NSMutableDictionary dictionary];
                NSDictionary *reply = [json isKindOfClass:NSDictionary.class] ? json : nil;
                NSString *responseID = NCLRString(reply[@"id"]);
                appearance[@"id"] = self.uuid.length > 0 ? self.uuid : (responseID ?: @"");
                if (![appearance[@"skins"] isKindOfClass:NSArray.class]) {
                    appearance[@"skins"] = @[];
                }
                if ([json isKindOfClass:NSDictionary.class] &&
                    [json[@"capes"] isKindOfClass:NSArray.class]) {
                    appearance[@"capes"] = json[@"capes"];
                } else {
                    // 服务端只回 204 时本地也要翻转选中状态，界面才不会残留旧披风。
                    NSMutableArray *capes = [NSMutableArray array];
                    for (id entry in appearance[@"capes"]) {
                        if (![entry isKindOfClass:NSDictionary.class]) continue;
                        NSMutableDictionary *cape = [entry mutableCopy];
                        BOOL active = [NCLRString(cape[@"id"]) isEqualToString:target];
                        cape[@"state"] = active ? @"ACTIVE" : @"INACTIVE";
                        [capes addObject:cape];
                    }
                    appearance[@"capes"] = capes;
                }
                NCLRSaveAppearance(appearance);
                completion(nil);
                return;
            }
            NSString *message = [json isKindOfClass:NSDictionary.class]
                ? (NCLRString(json[@"errorMessage"]) ?: NCLRString(json[@"path"])) : nil;
            completion(message.length > 0 ? message
                : [NSString stringWithFormat:@"切换披风失败（HTTP %ld）", (long)status]);
        });
    }] resume];
}

- (void)uploadSkinData:(NSData *)png
               variant:(NSString *)variant
            completion:(void (^)(NSString *))completion {
    if (png.length == 0) {
        completion(@"皮肤文件为空");
        return;
    }
    if (self.token.length == 0) {
        completion(@"请先登录 Microsoft 正版账号");
        return;
    }
    if (NCLRTokenExpired(self.token)) {
        __weak typeof(self) weakSelf = self;
        [self ensureValidTokenWithCompletion:^(NSString *token, NSString *error) {
            NCLRAuth *auth = weakSelf;
            if (auth == nil) return;
            if (error.length > 0 || token.length == 0 || NCLRTokenExpired(token)) {
                completion(error.length > 0 ? error : @"正版登录已过期，请重新登录");
                return;
            }
            [auth uploadSkinData:png variant:variant completion:completion];
        }];
        return;
    }
    NSString *boundary = [NSString stringWithFormat:@"NCLR-%@", NSUUID.UUID.UUIDString];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://api.minecraftservices.com/minecraft/profile/skins"]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 25.0;
    [request setValue:[@"Bearer " stringByAppendingString:self.token] forHTTPHeaderField:@"Authorization"];
    [request setValue:[@"multipart/form-data; boundary=" stringByAppendingString:boundary]
   forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = NCLRSkinMultipartBody(boundary, variant ?: @"classic", png);
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [(NSHTTPURLResponse *)response statusCode];
        NSDictionary *json = data.length
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                completion(error.localizedDescription ?: @"无法连接 Minecraft 皮肤服务");
                return;
            }
            if (status == 200 || status == 204) {
                completion(nil);
                return;
            }
            NSString *message = [json isKindOfClass:NSDictionary.class]
                ? (NCLRString(json[@"errorMessage"]) ?: NCLRString(json[@"path"])) : nil;
            completion(message.length ? message
                : [NSString stringWithFormat:@"同步失败（HTTP %ld）", (long)status]);
        });
    }] resume];
}

- (void)fetchProfileWithToken:(NSString *)token completion:(NCLRAuthCompletion)completion {
    [self reportProgress:0.95 status:@"正在读取玩家档案…"];
    __weak typeof(self) weakSelf = self;
    NSMutableURLRequest *request = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:@"https://api.minecraftservices.com/minecraft/profile"]];
    [request setValue:[NSString stringWithFormat:@"Bearer %@", token]
   forHTTPHeaderField:@"Authorization"];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = [(NSHTTPURLResponse *)response statusCode];
            id profile = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSString *name = [profile isKindOfClass:NSDictionary.class] ? NCLRString(profile[@"name"]) : nil;
            NSString *uuid = [profile isKindOfClass:NSDictionary.class] ? NCLRString(profile[@"id"]) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                NCLRAuth *auth = weakSelf;
                if (error || status != 200 || !NCLRAvatarURLForName(name) || uuid.length != 32) {
                    [auth.authSafari dismissViewControllerAnimated:YES completion:nil];
                    auth.authSafari = nil;
                    completion(nil, nil, error.localizedDescription ?: @"无法读取 Minecraft 正版玩家资料");
                    return;
                }
                NCLRSaveAppearance(profile);
                auth.token = token;
                auth.name = name;
                auth.uuid = uuid;
                auth.avatarURL = NCLRAvatarURLForName(name);
                NCLRKeychainWrite(token);
                NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
                [defaults setObject:name forKey:kNCLRAccountNameKey];
                [defaults setObject:uuid forKey:kNCLRAccountUUIDKey];
                // 有新的 refresh_token 才更新，普通头像/资料刷新不能把续期凭据冲掉。
                if (auth.pendingRefreshToken.length > 0) {
                    auth.refreshToken = auth.pendingRefreshToken;
                    auth.pendingRefreshToken = nil;
                    NCLRKeychainWriteAccount(kNCLRRefreshAccount, auth.refreshToken);
                }
                if (auth.clientId.length > 0) {
                    [defaults setObject:auth.clientId forKey:kNCLRAuthClientKey];
                }
                [[NSNotificationCenter defaultCenter] postNotificationName:NCLRAvatarUpdatedNotification object:auth];
                [weakSelf.authSafari dismissViewControllerAnimated:YES completion:nil];
                weakSelf.authSafari = nil;
                [auth reportProgress:1.0 status:@"登录完成"];
                completion(token, name, nil);
            });
        }] resume];
}
@end

#pragma mark - 繁花梦 API

static NSString *FHMString(id value) {
    return [value isKindOfClass:NSString.class] ? value : nil;
}

static NSString *FHMTrimmed(NSString *value) {
    return [value stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/// 数字点分版本比较："10.31" < "10.32" < "10.31.1"，缺段按 0 补，非数字段按 0。
static NSComparisonResult FHMVersionCompare(NSString *left, NSString *right) {
    NSArray<NSString *> *a = [(left ?: @"") componentsSeparatedByString:@"."];
    NSArray<NSString *> *b = [(right ?: @"") componentsSeparatedByString:@"."];
    NSUInteger count = MAX(a.count, b.count);
    for (NSUInteger index = 0; index < count; index++) {
        NSInteger x = index < a.count ? a[index].integerValue : 0;
        NSInteger y = index < b.count ? b[index].integerValue : 0;
        if (x < y) return NSOrderedAscending;
        if (x > y) return NSOrderedDescending;
    }
    return NSOrderedSame;
}

/// Win 版 LauncherHandshake.Trim：错误正文最多带 120 个字符。
static NSString *FHMTrimText(NSString *text) {
    NSString *trimmed = FHMTrimmed(text ?: @"");
    if (trimmed.length <= 120) return trimmed;
    return [[trimmed substringToIndex:120] stringByAppendingString:@"…"];
}

/// 服务端可能给 "06:00"，也可能给当天 tick（0–24000），统一成 24 小时制。
static NSString *FHMClockText(id value) {
    if ([value isKindOfClass:NSNumber.class]) {
        double ticks = [value doubleValue];
        NSInteger minute = (NSInteger)floor(ticks / 24000.0 * 1440.0) % 1440;
        if (minute < 0) minute += 1440;
        return [NSString stringWithFormat:@"%02ld:%02ld", (long)(minute / 60), (long)(minute % 60)];
    }
    if ([value isKindOfClass:NSString.class]) return value;
    return nil;
}

/// Win 版 FormatShort 的时长口径：X时Y分 / Y分。
static NSString *FHMShortPlaytime(long long seconds) {
    if (seconds <= 0) return nil;
    long long hours = seconds / 3600;
    long long minutes = (seconds % 3600) / 60;
    if (hours <= 0) return [NSString stringWithFormat:@"%lld分", MAX(1LL, minutes)];
    if (minutes == 0) return [NSString stringWithFormat:@"%lld时", hours];
    return [NSString stringWithFormat:@"%lld时%lld分", hours, minutes];
}

/// 个人主页 ShortDuration 的时长口径：X 小时 Y 分 / X 小时 / Y 分钟。
static NSString *FHMProfileDuration(long long seconds) {
    if (seconds <= 0) return @"0 分钟";
    if (seconds < 3600) return [NSString stringWithFormat:@"%lld 分钟", MAX(1LL, seconds / 60)];
    long long hours = seconds / 3600;
    long long minutes = (seconds % 3600) / 60;
    return minutes > 0 ? [NSString stringWithFormat:@"%lld 小时 %lld 分", hours, minutes]
                       : [NSString stringWithFormat:@"%lld 小时", hours];
}

/// 个人主页总计时长：数字 30pt，单位 12.5pt，和 Win 版 PtBig 的混排一致。
static NSAttributedString *FHMAttributedPlaytime(long long seconds) {
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc] init];
    UIFont *numberFont = [UIFont systemFontOfSize:30.0 weight:UIFontWeightSemibold];
    UIFont *unitFont = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
    NSDictionary *numberAttrs = @{NSFontAttributeName : numberFont,
                                  NSForegroundColorAttributeName : NCLRColor(1.0, 1.0, 1.0, 1.0)};
    NSDictionary *unitAttrs = @{NSFontAttributeName : unitFont,
                                NSForegroundColorAttributeName : NCLRColor(0.58, 0.58, 0.58, 1.0)};
    long long hours = seconds / 3600;
    long long minutes = (seconds % 3600) / 60;
    if (hours > 0) {
        [text appendAttributedString:[[NSAttributedString alloc]
            initWithString:[NSString stringWithFormat:@"%lld", hours] attributes:numberAttrs]];
        [text appendAttributedString:[[NSAttributedString alloc]
            initWithString:@" 小时 " attributes:unitAttrs]];
    }
    [text appendAttributedString:[[NSAttributedString alloc]
        initWithString:[NSString stringWithFormat:@"%lld", minutes] attributes:numberAttrs]];
    [text appendAttributedString:[[NSAttributedString alloc]
        initWithString:@" 分钟" attributes:unitAttrs]];
    return text;
}

static NSAttributedString *FHMLoadingPlaytime(void) {
    UIFont *numberFont = [UIFont systemFontOfSize:30.0 weight:UIFontWeightSemibold];
    UIFont *unitFont = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
    NSDictionary *attrs = @{NSFontAttributeName : numberFont,
                            NSForegroundColorAttributeName : NCLRColor(0.58, 0.58, 0.58, 1.0)};
    NSDictionary *unitAttrs = @{NSFontAttributeName : unitFont,
                                NSForegroundColorAttributeName : NCLRColor(0.58, 0.58, 0.58, 1.0)};
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc]
        initWithString:@"—" attributes:attrs];
    [text appendAttributedString:[[NSAttributedString alloc]
        initWithString:@" 读取中" attributes:unitAttrs]];
    return text;
}

static NSAttributedString *FHMPlaytimeStatusText(NSString *status) {
    UIFont *numberFont = [UIFont systemFontOfSize:30.0 weight:UIFontWeightSemibold];
    UIFont *unitFont = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
    NSDictionary *attrs = @{NSFontAttributeName : numberFont,
                            NSForegroundColorAttributeName : NCLRColor(0.58, 0.58, 0.58, 1.0)};
    NSDictionary *unitAttrs = @{NSFontAttributeName : unitFont,
                                NSForegroundColorAttributeName : NCLRColor(0.58, 0.58, 0.58, 1.0)};
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc]
        initWithString:@"—" attributes:attrs];
    [text appendAttributedString:[[NSAttributedString alloc]
        initWithString:[NSString stringWithFormat:@" %@", status ?: @""] attributes:unitAttrs]];
    return text;
}

static NSString *const FHMIPv6Endpoint = @"mc6.mcfhm.cn:25565";
static NSString *const FHMIPv4Endpoint = @"frp-oak.com:26122";

static NSString *FHMURLQueryValue(NSString *value) {
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    NSString *text = value ?: @"";
    return [text stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

/// Win 启动器的自动选路：IPv6 直连优先，连不上退回 frp。
static BOOL FHMIsAutoAddress(NSString *address) {
    NSString *value = FHMTrimmed(address ?: @"").lowercaseString;
    return value.length == 0 || [value isEqualToString:@"auto"] ||
        [value isEqualToString:@"mcfhm.cn"] || [value isEqualToString:@"mcfhm.cn:25565"];
}

/// TCP 握手耗时，失败返回 -1；和 Win 端 EndpointSelector 的探测方式一致。
static NSInteger FHMTCPProbe(NSString *host, uint16_t port, int family) {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = family;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    NSString *service = [NSString stringWithFormat:@"%d", (int)port];
    struct addrinfo *addresses = NULL;
    if (getaddrinfo(host.UTF8String, service.UTF8String, &hints, &addresses) != 0) return -1;
    NSInteger best = -1;
    for (struct addrinfo *entry = addresses; entry != NULL; entry = entry->ai_next) {
        int handle = socket(entry->ai_family, entry->ai_socktype, entry->ai_protocol);
        if (handle < 0) continue;
        fcntl(handle, F_SETFL, O_NONBLOCK);
        CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        BOOL connected = NO;
        int result = connect(handle, entry->ai_addr, entry->ai_addrlen);
        if (result == 0) {
            connected = YES;
        } else if (errno == EINPROGRESS) {
            fd_set writable;
            FD_ZERO(&writable);
            FD_SET(handle, &writable);
            struct timeval timeout;
            timeout.tv_sec = 2;
            timeout.tv_usec = 500000;
            if (select(handle + 1, NULL, &writable, NULL, &timeout) > 0) {
                int soError = 0;
                socklen_t soLength = sizeof(soError);
                if (getsockopt(handle, SOL_SOCKET, SO_ERROR, &soError, &soLength) == 0 && soError == 0) {
                    connected = YES;
                }
            }
        }
        if (connected) {
            NSInteger elapsed = (NSInteger)((CFAbsoluteTimeGetCurrent() - started) * 1000.0);
            if (best < 0 || elapsed < best) best = elapsed;
        }
        close(handle);
        if (connected) break;
    }
    freeaddrinfo(addresses);
    return best;
}

/// 服务端下发的配置、状态与进服票据。接口地址与 Win 启动器一致：
/// api.mcfhm.cn/api/config、/api/status，进服前走 /session 换票再提交 /handshake。
@interface FHMApi : NSObject <NSURLSessionTaskDelegate>
@property (nonatomic, copy) NSString *baseURLString;
@property (nonatomic, strong) NSDictionary *config;
/// /api/config 的 ios 频道（服务端已经在下发，客户端按它做版本闸门）。
@property (nonatomic, assign) BOOL iosChannelEnabled;
@property (nonatomic, copy) NSString *iosLatestVersion;
@property (nonatomic, copy) NSString *iosMinVersion;
/// 顶层 minLauncherVersion：ios 频道缺失或未写 minVersion 时的兜底闸门。
@property (nonatomic, copy) NSString *globalMinVersion;
@property (nonatomic, copy) NSString *iosDownloadURLString;
@property (nonatomic, copy) NSString *iosReleaseNotes;
@property (nonatomic, copy) NSString *iosMinOs;
@property (nonatomic, assign) BOOL iosForceUpdate;
@property (nonatomic, strong) NSDictionary *status;
@property (nonatomic, strong) NSArray *worldsFallback;
@property (nonatomic) NSInteger statusRoundTripMs;
@property (nonatomic, strong) NSDate *configLoadedAt;
@property (nonatomic, strong) NSDate *configRefreshAt;
@property (nonatomic, strong) NSDate *statusLoadedAt;
@property (nonatomic, strong) NSURLSession *session;
+ (instancetype)shared;
- (NSDictionary *)announcement;
- (NSDictionary *)banNotice;
- (NSString *)serverTitle;
- (NSString *)configuredServerAddress;
- (BOOL)serverAddressIsAuto;
- (NSString *)serverAddressDisplay;
- (NSString *)serverAddressText;
- (NSString *)serverVersionText;
- (NSDictionary *)statusAnnouncementInfo;
- (NSString *)statusAnnouncementText;
- (NSInteger)latencyMilliseconds;
- (NSArray *)changelogReleases;
/// 把 Mojang 官方下载地址换成 /api/config 里 downloadMirror 指定的加速线路；
/// 没配置或不是官方域名时原样返回。
- (NSString *)mirrorURLForURL:(NSString *)url;
- (void)refreshPlayerStatsWithName:(NSString *)name
                        completion:(void (^)(NSDictionary *stats))completion;
- (void)checkBanWithName:(NSString *)name
                     uuid:(NSString *)uuid
               completion:(void (^)(BOOL banned, NSDictionary *ban))completion;
- (BOOL)serverOnline;
- (NSInteger)playersOnlineNumber;
- (NSInteger)playersMaxNumber;
- (long long)playtimeSeconds;
- (NSString *)playtimeText;
- (NSString *)latencyText;
- (NSArray *)worlds;
@property (nonatomic, copy) NSString *endpointAddress;
@property (nonatomic, strong) NSDate *endpointAt;
@property (nonatomic) NSInteger endpointIpv6Ms;
@property (nonatomic) NSInteger endpointIpv4Ms;
- (void)refreshEndpoint;
- (void)refreshEndpointWithCompletion:(void (^)(void))completion;
- (NSString *)joinAddress;
- (void)refreshConfig:(void (^)(BOOL ok))completion;
- (BOOL)configRefreshDue;
- (void)refreshStatus:(void (^)(BOOL ok))completion;
- (void)postJSONDetailed:(NSString *)urlString
                    body:(NSDictionary *)body
              completion:(void (^)(id json, NSInteger status,
                                   NSString *bodyText, NSString *error))completion;
- (void)verifyJoinWithToken:(NSString *)token
                 completion:(void (^)(NSString *error, NSDictionary *ban))completion;
/// 版本闸门：以 config.ios 为准。
- (void)parseIOSChannel;
- (NSString *)launcherVersionString;
- (BOOL)iosUpdateRequired;
- (BOOL)iosUpdateAvailable;
- (BOOL)iosSystemUnsupported;
- (NSURL *)iosUpdateURL;
- (NSString *)iosUpdateSummary;
@end

@implementation FHMApi

+ (instancetype)shared {
    static FHMApi *api;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ api = [[FHMApi alloc] init]; });
    return api;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _baseURLString = @"https://api.mcfhm.cn";
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        configuration.timeoutIntervalForRequest = 12.0;
        configuration.timeoutIntervalForResource = 20.0;
        _session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:nil];
        // 和 Win 版 endpoint-cache.json 一样，把上次选路结果留到下次冷启动，避免每次先等探测。
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSString *cached = [defaults stringForKey:@"FHMEndpointAddress"];
        NSTimeInterval cachedAt = [defaults doubleForKey:@"FHMEndpointAt"];
        if (cached.length > 0 && cachedAt > 0 &&
            NSDate.date.timeIntervalSince1970 - cachedAt < 120.0) {
            _endpointAddress = cached;
            _endpointAt = [NSDate dateWithTimeIntervalSince1970:cachedAt];
            _endpointIpv6Ms = [defaults integerForKey:@"FHMEndpointIpv6Ms"];
            _endpointIpv4Ms = [defaults integerForKey:@"FHMEndpointIpv4Ms"];
        }
    }
    return self;
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    // 带正版令牌的请求不跟随跳转，免得令牌被转到别的域上。
    completionHandler(nil);
}

- (NSDictionary *)dictionary:(id)value {
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

- (NSDictionary *)configDictionary {
    return [self dictionary:self.config] ?: @{};
}

- (NSDictionary *)statusDictionary {
    return [self dictionary:self.status] ?: @{};
}

- (NSDictionary *)announcement {
    return [self dictionary:self.configDictionary[@"announcement"]];
}

- (NSDictionary *)banNotice {
    return [self dictionary:self.configDictionary[@"banNotice"]];
}

- (NSString *)serverTitle {
    NSString *name = FHMString(self.configDictionary[@"serverName"]);
    return name.length > 0 ? name : @"繁花梦服务器";
}

- (NSString *)configuredServerAddress {
    NSString *address = FHMString(self.configDictionary[@"serverAddress"]);
    if (address.length == 0) address = FHMString(self.configDictionary[@"address"]);
    return FHMTrimmed(address ?: @"");
}

- (BOOL)serverAddressIsAuto {
    return FHMIsAutoAddress([self configuredServerAddress]);
}

- (NSString *)serverAddressDisplay {
    if ([self serverAddressIsAuto]) return @"自动选路";
    NSString *address = [self configuredServerAddress];
    return address.length > 0 ? address : @"mcfhm.cn";
}

- (NSString *)serverAddressText {
    NSString *address = [self configuredServerAddress];
    if (FHMIsAutoAddress(address)) {
        return self.endpointAddress.length > 0 ? self.endpointAddress : @"mcfhm.cn";
    }
    return address.length > 0 ? address : @"mcfhm.cn";
}

- (NSString *)serverVersionText {
    NSString *version = FHMString([self statusDictionary][@"version"]);
    if (version.length == 0) version = FHMString(self.configDictionary[@"gameVersion"]);
    if (version.length == 0) version = @"26.3";
    if ([version.lowercaseString hasPrefix:@"fhm"]) return version;
    return [NSString stringWithFormat:@"FHM-Core %@", version];
}

- (BOOL)serverOnline {
    id online = [self statusDictionary][@"online"];
    return [online isKindOfClass:NSNumber.class] && [online boolValue];
}

- (NSInteger)playersOnlineNumber {
    id players = [self statusDictionary][@"players"];
    if (![players isKindOfClass:NSDictionary.class]) return 0;
    id value = ((NSDictionary *)players)[@"online"];
    return [value isKindOfClass:NSNumber.class] ? [value integerValue] : 0;
}

- (NSInteger)playersMaxNumber {
    id players = [self statusDictionary][@"players"];
    if (![players isKindOfClass:NSDictionary.class]) return 0;
    id value = ((NSDictionary *)players)[@"max"];
    return [value isKindOfClass:NSNumber.class] ? [value integerValue] : 0;
}

- (long long)playtimeSeconds {
    id playtime = [self statusDictionary][@"playtime"];
    if (![playtime isKindOfClass:NSDictionary.class]) return 0;
    id value = ((NSDictionary *)playtime)[@"totalSeconds"];
    return [value isKindOfClass:NSNumber.class] ? [value longLongValue] : 0;
}

- (NSString *)playtimeText {
    return FHMShortPlaytime(self.playtimeSeconds);
}

- (NSInteger)latencyMilliseconds {
    id value = [self statusDictionary][@"latencyMs"];
    if ([value isKindOfClass:NSNumber.class]) return [value integerValue];
    // 服务端未上报时用本次 /api/status 往返时延兜底，和 Win 版一致。
    return self.statusRoundTripMs > 0 ? self.statusRoundTripMs : -1;
}

- (NSString *)latencyText {
    NSInteger value = [self latencyMilliseconds];
    return value >= 0 ? [NSString stringWithFormat:@"%ld ms", (long)value] : nil;
}

- (NSArray *)changelogReleases {
    id value = [self configDictionary][@"changelog"];
    return [value isKindOfClass:NSArray.class] ? value : @[];
}

- (NSString *)mirrorURLForURL:(NSString *)url {
    if (url.length == 0) return url;
    // 服务端在 /api/config 里下发：
    //   "downloadMirror": { "pistonMeta": "https://dl.example.com/piston-meta",
    //                       "pistonData": "https://dl.example.com/piston-data",
    //                       "resources":  "https://dl.example.com/resources" }
    // 加速线路只要按原路径反代即可（/mc/game/...、/v1/objects/...、/ab/abcd...）；
    // 字段留空就继续走官方。
    NSDictionary *mirror = [self dictionary:self.configDictionary[@"downloadMirror"]];
    if (mirror.count == 0) return url;
    // 去掉末尾斜杠，避免拼出 //mc/game。
    NSString *(^normalize)(NSString *) = ^NSString *(NSString *base) {
        NSString *trimmed = [base stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        while ([trimmed hasSuffix:@"/"]) {
            trimmed = [trimmed substringToIndex:trimmed.length - 1];
        }
        return trimmed;
    };
    NSString *pistonMeta = FHMString(mirror[@"pistonMeta"]);
    NSString *pistonData = FHMString(mirror[@"pistonData"]);
    NSString *resources = FHMString(mirror[@"resources"]);
    NSString *officialMeta = @"https://piston-meta.mojang.com";
    NSString *officialData = @"https://piston-data.mojang.com";
    NSString *officialAssets = @"https://resources.download.minecraft.net";
    if (pistonMeta.length > 0 && [url hasPrefix:[officialMeta stringByAppendingString:@"/"]]) {
        return [normalize(pistonMeta) stringByAppendingString:[url substringFromIndex:officialMeta.length]];
    }
    if (pistonData.length > 0 && [url hasPrefix:[officialData stringByAppendingString:@"/"]]) {
        return [normalize(pistonData) stringByAppendingString:[url substringFromIndex:officialData.length]];
    }
    if (resources.length > 0 && [url hasPrefix:[officialAssets stringByAppendingString:@"/"]]) {
        return [normalize(resources) stringByAppendingString:[url substringFromIndex:officialAssets.length]];
    }
    return url;
}

- (void)refreshPlayerStatsWithName:(NSString *)name
                        completion:(void (^)(NSDictionary *stats))completion {
    NSString *trimmed = FHMTrimmed(name ?: @"");
    if (trimmed.length == 0) {
        if (completion) completion(nil);
        return;
    }
    NSString *encoded = FHMURLQueryValue(trimmed);
    NSString *url = [self.baseURLString stringByAppendingFormat:@"/api/player?name=%@", encoded];
    [self getJSON:url completion:^(id json, NSInteger status, NSString *error) {
        BOOL ok = error == nil && [json isKindOfClass:NSDictionary.class];
        if (ok) {
            NSDictionary *reply = json;
            id flag = reply[@"ok"];
            BOOL success = [flag isKindOfClass:NSNumber.class] ? [flag boolValue] : (reply[@"name"] != nil);
            ok = success;
        }
        if (completion) completion(ok ? json : nil);
    }];
}

- (void)checkBanWithName:(NSString *)name
                     uuid:(NSString *)uuid
               completion:(void (^)(BOOL banned, NSDictionary *ban))completion {
    NSString *player = FHMTrimmed(name ?: @"");
    NSString *identifier = FHMTrimmed(uuid ?: @"");
    if (player.length == 0 && identifier.length == 0) {
        if (completion) completion(NO, nil);
        return;
    }
    NSString *encodedName = FHMURLQueryValue(player);
    NSString *encodedUuid = FHMURLQueryValue(identifier);
    NSString *url = [self.baseURLString stringByAppendingFormat:
        @"/api/ban?name=%@&uuid=%@", encodedName, encodedUuid];
    [self getJSON:url completion:^(id json, NSInteger status, NSString *error) {
        // 查不到封禁状态时不阻断启动，交给进服握手兜底，和 Win 版一样。
        if (error != nil || ![json isKindOfClass:NSDictionary.class]) {
            if (completion) completion(NO, nil);
            return;
        }
        NSDictionary *reply = json;
        id bannedValue = reply[@"banned"];
        BOOL banned = [bannedValue isKindOfClass:NSNumber.class] && [bannedValue boolValue];
        NSDictionary *ban = [self dictionary:reply[@"ban"]];
        if (ban != nil && FHMString(ban[@"name"]).length == 0) ban = nil;
        // Win 版口径：只有同时拿到封禁记录才算命中，避免 banned 字段脏数据误拦。
        if (banned && ban == nil) banned = NO;
        if (completion) completion(banned, ban);
    }];
}

- (NSDictionary *)statusAnnouncementInfo {
    return [self dictionary:[self statusDictionary][@"announcementInfo"]];
}

- (NSString *)statusAnnouncementText {
    return FHMString([self statusDictionary][@"announcement"]);
}

- (NSArray *)worlds {
    id worlds = [self statusDictionary][@"worlds"];
    if ([worlds isKindOfClass:NSArray.class]) return worlds;
    return self.worldsFallback ?: @[];
}

- (void)refreshEndpoint {
    [self refreshEndpointWithCompletion:nil];
}

- (void)refreshEndpointWithCompletion:(void (^)(void))completion {
    if (self.endpointAddress.length > 0 && self.endpointAt != nil &&
        [NSDate.date timeIntervalSinceDate:self.endpointAt] < 60.0) {
        if (completion) completion();
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    dispatch_async(queue, ^{
        __block NSInteger ipv6 = -1;
        __block NSInteger ipv4 = -1;
        dispatch_group_t group = dispatch_group_create();
        dispatch_group_async(group, queue, ^{
            ipv6 = FHMTCPProbe(@"mc6.mcfhm.cn", 25565, AF_INET6);
        });
        dispatch_group_async(group, queue, ^{
            ipv4 = FHMTCPProbe(@"frp-oak.com", 26122, AF_INET);
        });
        dispatch_group_notify(group, dispatch_get_main_queue(), ^{
            FHMApi *api = weakSelf;
            if (api == nil) return;
            api.endpointIpv6Ms = ipv6;
            api.endpointIpv4Ms = ipv4;
            if (ipv6 >= 0 && ipv4 >= 0) {
                api.endpointAddress = (ipv6 <= ipv4 * 1.2 + 15) ? FHMIPv6Endpoint : FHMIPv4Endpoint;
            } else if (ipv6 >= 0) {
                api.endpointAddress = FHMIPv6Endpoint;
            } else if (ipv4 >= 0) {
                api.endpointAddress = FHMIPv4Endpoint;
            }
            api.endpointAt = NSDate.date;
            NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
            if (api.endpointAddress.length > 0) {
                [defaults setObject:api.endpointAddress forKey:@"FHMEndpointAddress"];
                [defaults setDouble:api.endpointAt.timeIntervalSince1970 forKey:@"FHMEndpointAt"];
                [defaults setInteger:api.endpointIpv6Ms forKey:@"FHMEndpointIpv6Ms"];
                [defaults setInteger:api.endpointIpv4Ms forKey:@"FHMEndpointIpv4Ms"];
            }
            if (completion) completion();
        });
    });
}

- (NSString *)joinAddress {
    NSString *configured = FHMString(self.configDictionary[@"serverAddress"]);
    if (configured.length == 0) configured = FHMString(self.configDictionary[@"address"]);
    if (!FHMIsAutoAddress(configured)) return configured;
    if (self.endpointAddress.length > 0) return self.endpointAddress;
    // 探测还没回来时先用 frp 顶着，它不依赖 IPv6。
    return FHMIPv4Endpoint;
}

- (void)sendRequest:(NSURLRequest *)request
         completion:(void (^)(id json, NSInteger status, NSString *error))completion {
    NSURLSessionDataTask *task = [self.session dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? ((NSHTTPURLResponse *)response).statusCode : 0;
        id json = nil;
        if (data.length > 0)
            json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSString *message = nil;
        if (error != nil) {
            message = error.code == NSURLErrorTimedOut ? @"连接超时" : @"网络连接失败";
        } else if (status < 200 || status >= 300) {
            message = [NSString stringWithFormat:@"HTTP %ld", (long)status];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(json, status, message);
        });
    }];
    [task resume];
}

- (void)getJSON:(NSString *)urlString
      completion:(void (^)(id json, NSInteger status, NSString *error))completion {
    NSURL *url = [NSURL URLWithString:urlString];
    if (url == nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(nil, 0, @"接口地址无效");
        });
        return;
    }
    NSURLRequest *request = [NSURLRequest requestWithURL:url
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:12.0];
    [self sendRequest:request completion:completion];
}

- (void)postJSON:(NSString *)urlString
             body:(NSDictionary *)body
       completion:(void (^)(id json, NSInteger status, NSString *error))completion {
    [self postJSONDetailed:urlString body:body
                completion:^(id json, NSInteger status, NSString *bodyText, NSString *error) {
        if (completion) completion(json, status, error);
    }];
}

/// 握手用：把响应正文一并带回来，错误提示才能和 Win 版一样附上服务端说明。
- (void)postJSONDetailed:(NSString *)urlString
                    body:(NSDictionary *)body
              completion:(void (^)(id json, NSInteger status,
                                   NSString *bodyText, NSString *error))completion {
    NSURL *url = [NSURL URLWithString:urlString];
    if (url == nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(nil, 0, @"", @"接口地址无效");
        });
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15.0];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[self.session dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? ((NSHTTPURLResponse *)response).statusCode : 0;
        id json = data.length > 0
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSString *text = data.length > 0
            ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        NSString *message = nil;
        if (error != nil) {
            message = error.code == NSURLErrorTimedOut ? @"连接超时" : @"网络连接失败";
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(json, status, text ?: @"", message);
        });
    }] resume];
}

- (void)refreshConfig:(void (^)(BOOL ok))completion {
    NSString *url = [self.baseURLString stringByAppendingString:@"/api/config"];
    [self getJSON:url completion:^(id json, NSInteger status, NSString *error) {
        BOOL ok = error == nil && [json isKindOfClass:NSDictionary.class];
        if (ok) {
            self.config = json;
            self.configLoadedAt = NSDate.date;
            [self parseIOSChannel];
            // 和 Win 版 MainWindow 一致：配置 5 分钟刷新一次。
            self.configRefreshAt = [NSDate dateWithTimeIntervalSinceNow:300.0];
        } else {
            // 失败 1 分钟后重试，期间保留上一份配置。
            self.configRefreshAt = [NSDate dateWithTimeIntervalSinceNow:60.0];
        }
        if (completion) completion(ok);
    }];
}

/// 服务端 ios 频道：enabled / latestVersion / minVersion / forceUpdate /
/// downloadUrl / releaseNotes / bundleId / minOs。字段缺失时按「没有闸门」处理，
/// 配置接口挂了也不能把玩家关在门外。
- (void)parseIOSChannel {
    self.globalMinVersion = FHMTrimmed(FHMString(self.configDictionary[@"minLauncherVersion"]) ?: @"");
    id channel = self.configDictionary[@"ios"];
    if (![channel isKindOfClass:NSDictionary.class]) {
        self.iosChannelEnabled = NO;
        self.iosLatestVersion = nil;
        self.iosMinVersion = nil;
        self.iosDownloadURLString = nil;
        self.iosReleaseNotes = nil;
        self.iosMinOs = nil;
        self.iosForceUpdate = NO;
        return;
    }
    NSDictionary *ios = channel;
    id enabled = ios[@"enabled"];
    self.iosChannelEnabled = [enabled isKindOfClass:NSNumber.class] ? [enabled boolValue] : YES;
    self.iosLatestVersion = FHMTrimmed(FHMString(ios[@"latestVersion"]) ?: @"");
    self.iosMinVersion = FHMTrimmed(FHMString(ios[@"minVersion"]) ?: @"");
    self.iosDownloadURLString = FHMTrimmed(FHMString(ios[@"downloadUrl"]) ?: @"");
    self.iosReleaseNotes = FHMTrimmed(FHMString(ios[@"releaseNotes"]) ?: @"");
    self.iosMinOs = FHMTrimmed(FHMString(ios[@"minOs"]) ?: @"");
    id force = ios[@"forceUpdate"];
    self.iosForceUpdate = [force isKindOfClass:NSNumber.class] ? [force boolValue] : NO;
}

- (NSString *)launcherVersionString {
    NSString *value = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    value = FHMTrimmed(FHMString(value) ?: @"");
    return value.length > 0 ? value : @"0";
}

/// 低于 minVersion，或服务端要求强更且低于 latestVersion，都必须先更新。
- (BOOL)iosUpdateRequired {
    NSString *current = [self launcherVersionString];
    // ios 频道没开或没写 minVersion 时，跟 Windows/macOS 一样服从顶层 minLauncherVersion。
    NSString *required = self.iosMinVersion.length > 0 ? self.iosMinVersion : self.globalMinVersion;
    if (required.length > 0 &&
        FHMVersionCompare(current, required) == NSOrderedAscending) {
        return YES;
    }
    if (!self.iosChannelEnabled) return NO;
    return self.iosForceUpdate && self.iosLatestVersion.length > 0 &&
        FHMVersionCompare(current, self.iosLatestVersion) == NSOrderedAscending;
}

- (BOOL)iosUpdateAvailable {
    if (!self.iosChannelEnabled || self.iosLatestVersion.length == 0) return NO;
    return FHMVersionCompare([self launcherVersionString], self.iosLatestVersion) == NSOrderedAscending;
}

- (BOOL)iosSystemUnsupported {
    if (self.iosMinOs.length == 0) return NO;
    return FHMVersionCompare(UIDevice.currentDevice.systemVersion, self.iosMinOs) == NSOrderedAscending;
}

/// downloadUrl 为空或不是网页地址时退回下载页，避免「去更新」点了没反应。
- (NSURL *)iosUpdateURL {
    NSString *value = self.iosDownloadURLString ?: @"";
    NSURL *url = value.length > 0 ? [NSURL URLWithString:value] : nil;
    NSString *scheme = url.scheme.lowercaseString;
    if (url != nil && ([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"])) {
        return url;
    }
    return [NSURL URLWithString:@"https://mc.mcfhm.cn/"];
}

- (NSString *)iosUpdateSummary {
    NSString *notes = self.iosReleaseNotes ?: @"";
    NSString *headline = [NSString stringWithFormat:@"当前版本 %@，最新版本 %@。",
        [self launcherVersionString], self.iosLatestVersion.length > 0 ? self.iosLatestVersion : @"未知"];
    return notes.length > 0 ? [headline stringByAppendingFormat:@"\n\n%@", notes] : headline;
}

- (BOOL)configRefreshDue {
    if (self.configRefreshAt == nil) return YES;
    return [NSDate.date compare:self.configRefreshAt] != NSOrderedAscending;
}

- (void)refreshStatus:(void (^)(BOOL ok))completion {
    NSString *url = [self.baseURLString stringByAppendingString:@"/api/status"];
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    [self getJSON:url completion:^(id json, NSInteger status, NSString *error) {
        self.statusRoundTripMs = (NSInteger)((CFAbsoluteTimeGetCurrent() - started) * 1000.0);
        BOOL ok = error == nil && [json isKindOfClass:NSDictionary.class];
        if (ok) {
            self.status = json;
            self.statusLoadedAt = NSDate.date;
            // 世界数据可能挂在 /api/status，也可能单独挂在 /api/worlds。
            id worlds = ((NSDictionary *)json)[@"worlds"];
            BOOL needWorldsFallback = ![worlds isKindOfClass:NSArray.class] ||
                ((NSArray *)worlds).count == 0;
            if (needWorldsFallback) {
                NSString *worldsURL = [self.baseURLString stringByAppendingString:@"/api/worlds"];
                [self getJSON:worldsURL completion:^(id reply, NSInteger code, NSString *worldsError) {
                    id list = reply;
                    if ([list isKindOfClass:NSDictionary.class])
                        list = ((NSDictionary *)list)[@"list"];
                    self.worldsFallback = [list isKindOfClass:NSArray.class] ? list : self.worldsFallback;
                    if (completion) completion(YES);
                }];
                return;
            }
            self.worldsFallback = nil;
        }
        if (completion) completion(ok);
    }];
}

- (BOOL)isLoopbackHost:(NSString *)host {
    if (host.length == 0) return NO;
    NSString *lower = host.lowercaseString;
    if ([lower isEqualToString:@"localhost"]) return YES;
    return [lower isEqualToString:@"127.0.0.1"] ||
        [lower isEqualToString:@"::1"] || [lower isEqualToString:@"[::1]"];
}

- (NSString *)hostFromAddress:(NSString *)address {
    NSString *value = FHMTrimmed(address ?: @"");
    if ([value containsString:@"://"]) {
        NSURL *url = [NSURL URLWithString:value];
        if (url.host.length > 0) return url.host;
    }
    NSRange colon = [value rangeOfString:@":"];
    if (colon.location != NSNotFound) return [value substringToIndex:colon.location];
    return value;
}

- (NSString *)handshakeURLString {
    if (self.configDictionary.count == 0) {
        return @"https://api.mcfhm.cn/api/launcher/handshake";
    }
    NSString *explicit = FHMString(self.configDictionary[@"launcherHandshakeUrl"]);
    if (explicit.length == 0) explicit = FHMString(self.configDictionary[@"handshakeUrl"]);
    explicit = FHMTrimmed(explicit ?: @"");
    if (explicit.length > 0) {
        NSString *trimmed = [explicit hasSuffix:@"/"]
            ? [explicit substringToIndex:explicit.length - 1] : explicit;
        if ([trimmed.lowercaseString hasSuffix:@"/handshake"]) return trimmed;
        return [trimmed stringByAppendingString:@"/handshake"];
    }
    // 没有下发 HTTPS 地址时，只允许本机调试走 HTTP；线上退回官方默认地址。
    NSString *host = [self hostFromAddress:[self serverAddressText]];
    if (![self isLoopbackHost:host]) return @"https://api.mcfhm.cn/api/launcher/handshake";
    return [NSString stringWithFormat:@"http://%@:38212/handshake", host];
}

- (NSString *)sessionURLString {
    if (self.configDictionary.count == 0) {
        return @"https://api.mcfhm.cn/api/launcher/session";
    }
    NSString *explicit = FHMString(self.configDictionary[@"launcherSessionUrl"]);
    explicit = FHMTrimmed(explicit ?: @"");
    if (explicit.length > 0) {
        return [explicit hasSuffix:@"/"] ? [explicit substringToIndex:explicit.length - 1] : explicit;
    }
    NSString *handshake = [self handshakeURLString];
    if (handshake.length > 0 && [handshake.lowercaseString hasSuffix:@"/handshake"]) {
        NSString *base = [handshake substringToIndex:handshake.length - @"/handshake".length];
        return [base stringByAppendingString:@"/session"];
    }
    return nil;
}

- (NSString *)insecureReasonForURL:(NSString *)urlString stage:(NSString *)stage {
    NSURL *url = [NSURL URLWithString:urlString];
    if (url == nil) return [NSString stringWithFormat:@"%@地址无效", stage];
    if ([url.scheme.lowercaseString isEqualToString:@"https"]) return nil;
    if ([self isLoopbackHost:url.host]) return nil;
    return [NSString stringWithFormat:@"%@地址不是 HTTPS，拒绝发送正版令牌：%@", stage, urlString];
}

- (NSDictionary *)banFromJSON:(id)json {
    if (![json isKindOfClass:NSDictionary.class]) return nil;
    id ban = ((NSDictionary *)json)[@"ban"];
    if (![ban isKindOfClass:NSDictionary.class]) return nil;
    NSString *name = FHMString(((NSDictionary *)ban)[@"name"]);
    return name.length > 0 ? ban : nil;
}

- (void)verifyJoinWithToken:(NSString *)token
                 completion:(void (^)(NSString *error, NSDictionary *ban))completion {
    if (token.length == 0) {
        if (completion) completion(@"没有可用的正版登录令牌，请重新登录", nil);
        return;
    }
    NSString *sessionURL = [self sessionURLString];
    NSString *handshakeURL = [self handshakeURLString];
    if (sessionURL.length == 0 || handshakeURL.length == 0) {
        if (completion) completion(@"服务端没有配置 HTTPS 进服校验地址，无法启动", nil);
        return;
    }
    NSString *insecure = [self insecureReasonForURL:sessionURL stage:@"正版校验"];
    if (insecure.length == 0) insecure = [self insecureReasonForURL:handshakeURL stage:@"进服校验"];
    if (insecure.length > 0) {
        if (completion) completion(insecure, nil);
        return;
    }

    __weak typeof(self) weakSelf = self;
    [self postJSONDetailed:sessionURL body:@{@"accessToken": token}
         completion:^(id json, NSInteger status, NSString *bodyText, NSString *error) {
        FHMApi *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        NSDictionary *ban = [strongSelf banFromJSON:json];
        // 先看传输错误：断网时 status 是 0，按状态码分支会报成
        // 「正版校验被拒绝（HTTP 0）」，把网络问题说成了服务端拒绝。
        if (error.length > 0) {
            if (completion) completion([NSString stringWithFormat:@"正版校验服务%@", error], nil);
            return;
        }
        if (status < 200 || status >= 300) {
            // 与 Win 版一致：把服务端正文（最多 120 字）带进提示。
            NSString *detail = FHMTrimText(bodyText);
            NSString *message = [NSString stringWithFormat:@"正版校验被拒绝（HTTP %ld）%@",
                (long)status, detail.length > 0 ? [@"：" stringByAppendingString:detail] : @""];
            if (completion) completion(message, ban);
            return;
        }
        NSDictionary *reply = [strongSelf dictionary:json];
        if (reply == nil) {
            if (completion) completion(@"正版校验服务返回了无法识别的内容", nil);
            return;
        }
        id ok = reply[@"ok"];
        if (![ok isKindOfClass:NSNumber.class] || ![ok boolValue]) {
            if (completion) completion(@"正版校验服务没有确认结果", ban);
            return;
        }
        NSString *ticket = FHMString(reply[@"token"]);
        if (ticket.length == 0) {
            if (completion) completion(@"正版校验服务没有返回票据", nil);
            return;
        }
        [strongSelf postJSONDetailed:handshakeURL body:@{@"v": @2, @"token": ticket}
                   completion:^(id replyJSON, NSInteger replyStatus, NSString *replyText, NSString *replyError) {
            FHMApi *innerSelf = weakSelf;
            if (innerSelf == nil) return;
            NSDictionary *replyBan = [innerSelf banFromJSON:replyJSON];
            if (replyError.length > 0) {
                if (completion) completion([NSString stringWithFormat:@"进服校验服务%@", replyError], nil);
                return;
            }
            if (replyStatus < 200 || replyStatus >= 300) {
                NSString *detail = FHMTrimText(replyText);
                NSString *message = [NSString stringWithFormat:@"进服校验被拒绝（HTTP %ld）%@",
                    (long)replyStatus, detail.length > 0 ? [@"：" stringByAppendingString:detail] : @""];
                if (completion) completion(message, replyBan);
                return;
            }
            NSDictionary *handshakeReply = [innerSelf dictionary:replyJSON];
            if (handshakeReply == nil) {
                if (completion) completion(@"进服校验服务返回了无法识别的内容", nil);
                return;
            }
            id replyOk = handshakeReply[@"ok"];
            if (![replyOk isKindOfClass:NSNumber.class] || ![replyOk boolValue]) {
                if (completion) completion(@"进服校验服务没有确认结果", replyBan);
                return;
            }
            if (completion) completion(nil, nil);
        }];
    }];
}

@end

#pragma mark - UI helpers

@interface NCLRPageController : UIViewController
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIStackView *stack;
@property (nonatomic, strong) NSLayoutConstraint *stackLeading;
@property (nonatomic, strong) NSLayoutConstraint *stackTrailing;
@property (nonatomic, copy) void (^onDataChanged)(void);
- (void)setupPage;
- (UILabel *)label:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color;
- (UIView *)card;
- (UIButton *)button:(NSString *)title action:(SEL)action primary:(BOOL)primary;
- (UILabel *)eyebrow:(NSString *)text;
- (UIView *)headerWithTitle:(NSString *)title
                   subtitle:(NSString *)subtitle
                actionTitle:(NSString *)actionTitle
                     action:(SEL)action;
- (UIView *)rowWithTitle:(NSString *)title detail:(NSString *)detail;
@end

@implementation NCLRPageController
- (void)setupPage {
    self.view.backgroundColor = UIColor.clearColor;
    self.scroll = [[UIScrollView alloc] init];
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.alwaysBounceVertical = YES;
    self.scroll.showsVerticalScrollIndicator = NO;
    [self.view addSubview:self.scroll];
    self.stack = [[UIStackView alloc] init];
    self.stack.axis = UILayoutConstraintAxisVertical;
    self.stack.spacing = 14.0;
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:self.stack];
    self.stackLeading = [self.stack.leadingAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.leadingAnchor constant:24.0];
    self.stackTrailing = [self.stack.trailingAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.trailingAnchor constant:-24.0];
    [NSLayoutConstraint activateConstraints:@[
        [self.scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        self.stackLeading,
        self.stackTrailing,
        [self.stack.topAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.topAnchor constant:18.0],
        [self.stack.bottomAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.bottomAnchor constant:-24.0],
    ]];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat width = self.view.bounds.size.width;
    CGFloat pad = width < 560.0 ? 14.0 : (width < 760.0 ? 18.0 : 24.0);
    self.stackLeading.constant = pad;
    self.stackTrailing.constant = -pad;
    UIEdgeInsets inset = self.scroll.contentInset;
    CGFloat originalBottomInset = MAX(16.0, self.view.safeAreaInsets.bottom + 12.0);
    inset.bottom = originalBottomInset / 3.0;
    self.scroll.contentInset = inset;
    self.scroll.verticalScrollIndicatorInsets = inset;
}

- (UILabel *)label:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.textColor = color;
    label.font = [UIFont systemFontOfSize:size weight:weight];
    label.numberOfLines = 0;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

- (UILabel *)eyebrow:(NSString *)text {
    UILabel *label = [self label:text size:9.0 weight:UIFontWeightBold
                            color:NCLRColor(0.50, 0.50, 0.50, 1.0)];
    label.attributedText = [[NSAttributedString alloc] initWithString:text attributes:@{
        NSKernAttributeName : @1.6
    }];
    return label;
}

- (UIView *)card {
    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = NCLRSurface();
    // Win 版卡片：10px 圆角 + 1px BorderColor
    card.layer.cornerRadius = 10.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = NCLRBorder().CGColor;
    card.clipsToBounds = YES;
    return card;
}

- (UIButton *)button:(NSString *)title action:(SEL)action primary:(BOOL)primary {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    button.layer.cornerRadius = 8.0;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:42.0].active = YES;
    if (primary) {
        [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        button.backgroundColor = NCLRAccent();
        [button setTitleColor:[UIColor.whiteColor colorWithAlphaComponent:0.62]
                     forState:UIControlStateDisabled];
    } else {
        [button setTitleColor:FHMSecondaryText() forState:UIControlStateNormal];
        button.backgroundColor = NCLRSurface();
        button.layer.borderWidth = 1.0;
        button.layer.borderColor = NCLRBorderStrong().CGColor;
    }
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UIView *)headerWithTitle:(NSString *)title
                   subtitle:(NSString *)subtitle
                actionTitle:(NSString *)actionTitle
                     action:(SEL)action {
    UIView *header = [[UIView alloc] init];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *titleLabel = [self label:title size:25.0 weight:UIFontWeightBold
                                color:FHMTextPrimary()];
    UILabel *subtitleLabel = [self label:subtitle size:11.0 weight:UIFontWeightRegular
                                   color:FHMTextTertiary()];
    [header addSubview:titleLabel];
    [header addSubview:subtitleLabel];
    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [titleLabel.topAnchor constraintEqualToAnchor:header.topAnchor],
        [subtitleLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [subtitleLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:4.0],
        [subtitleLabel.bottomAnchor constraintEqualToAnchor:header.bottomAnchor],
    ]];
    if (actionTitle.length > 0) {
        UIButton *button = [self button:actionTitle action:action primary:NO];
        [header addSubview:button];
        [NSLayoutConstraint activateConstraints:@[
            [button.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
            [button.centerYAnchor constraintEqualToAnchor:titleLabel.centerYAnchor],
            [button.widthAnchor constraintGreaterThanOrEqualToConstant:100.0],
        ]];
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:button.leadingAnchor constant:-12.0].active = YES;
    } else {
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:header.trailingAnchor].active = YES;
    }
    return header;
}

- (UIView *)rowWithTitle:(NSString *)title detail:(NSString *)detail {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *titleLabel = [self label:title size:14.0 weight:UIFontWeightSemibold
                                color:FHMTextPrimary()];
    UILabel *detailLabel = [self label:detail size:11.0 weight:UIFontWeightRegular
                                 color:FHMTextTertiary()];
    [row addSubview:titleLabel];
    [row addSubview:detailLabel];
    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor],
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor],
        [detailLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [detailLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:3.0],
        [detailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor],
        [detailLabel.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
    ]];
    return row;
}
@end

#pragma mark - Pages

// A small, unlit voxel scene. Each face samples the account's original texture.
@interface NCLRPlayerStage : SCNView
- (void)showSkin:(UIImage *)skin cape:(UIImage *)cape slim:(BOOL)slim;
@end

static NSArray<SCNMaterial *> *NCLRPlayerMaterials(UIImage *atlas, NSInteger u, NSInteger v,
                                                     NSInteger w, NSInteger h, NSInteger d,
                                                     CGFloat atlasHeight, UIColor *fallback) {
    CGRect faces[] = {
        CGRectMake(u + d, v + d, w, h), CGRectMake(u + d + w, v + d, d, h),
        CGRectMake(u + 2*d + w, v + d, w, h), CGRectMake(u, v + d, d, h),
        CGRectMake(u + d, v, w, d), CGRectMake(u + d + w, v, w, d),
    };
    NSMutableArray *materials = [NSMutableArray arrayWithCapacity:6];
    for (NSUInteger i = 0; i < 6; i++) {
        SCNMaterial *material = [SCNMaterial material];
        material.lightingModelName = SCNLightingModelConstant;
        material.diffuse.magnificationFilter = SCNFilterModeNearest;
        material.diffuse.minificationFilter = SCNFilterModeNearest;
        material.diffuse.contents = fallback;
        CGImageRef image = atlas.CGImage;
        if (image) {
            CGFloat sx = CGImageGetWidth(image) / 64.0;
            CGFloat sy = CGImageGetHeight(image) / atlasHeight;
            CGRect face = faces[i];
            CGRect pixels = CGRectMake(face.origin.x * sx, face.origin.y * sy, face.size.width * sx, face.size.height * sy);
            CGImageRef crop = CGImageCreateWithImageInRect(image, pixels);
            if (crop) {
                material.diffuse.contents = [UIImage imageWithCGImage:crop];
                CGImageRelease(crop);
            }
        }
        [materials addObject:material];
    }
    return materials;
}

@implementation NCLRPlayerStage {
    SCNNode *_model;
    CGFloat _yaw;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame options:nil];
    if (!self) return nil;
    self.scene = [SCNScene scene];
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;
    self.antialiasingMode = SCNAntialiasingModeMultisampling2X;
    self.preferredFramesPerSecond = 30;
    self.accessibilityLabel = @"玩家模型，可拖动旋转";
    self.isAccessibilityElement = YES;
    SCNNode *camera = [SCNNode node];
    camera.camera = [SCNCamera camera];
    camera.camera.usesOrthographicProjection = YES;
    camera.camera.orthographicScale = 21;
    camera.position = SCNVector3Make(0, 6, 50);
    camera.eulerAngles = SCNVector3Make(-0.12, 0, 0);
    [self.scene.rootNode addChildNode:camera];
    self.pointOfView = camera;
    _yaw = -0.55;
    [self addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(rotatePlayer:)]];
    [self showSkin:nil cape:nil slim:NO];
    return self;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    self.playing = self.window != nil && !UIAccessibilityIsReduceMotionEnabled();
}

- (void)rotatePlayer:(UIPanGestureRecognizer *)gesture {
    _yaw += [gesture translationInView:self].x * 0.018;
    _model.eulerAngles = SCNVector3Make(0, _yaw, 0);
    [gesture setTranslation:CGPointZero inView:self];
}

- (SCNNode *)boxWithAtlas:(UIImage *)atlas uv:(CGPoint)uv size:(SCNVector3)size
                 position:(SCNVector3)position atlasHeight:(CGFloat)atlasHeight color:(UIColor *)color {
    SCNBox *box = [SCNBox boxWithWidth:size.x height:size.y length:size.z chamferRadius:0];
    box.materials = NCLRPlayerMaterials(atlas, uv.x, uv.y, size.x, size.y, size.z, atlasHeight, color);
    SCNNode *part = [SCNNode nodeWithGeometry:box];
    part.position = position;
    [_model addChildNode:part];
    return part;
}

- (void)showSkin:(UIImage *)skin cape:(UIImage *)cape slim:(BOOL)slim {
    [_model removeFromParentNode];
    _model = [SCNNode node];
    [self.scene.rootNode addChildNode:_model];
    _model.eulerAngles = SCNVector3Make(0, _yaw, 0);
    BOOL legacy = skin && CGImageGetWidth(skin.CGImage) == 2 * CGImageGetHeight(skin.CGImage);
    CGFloat height = legacy ? 32 : 64;
    CGFloat arm = slim ? 3 : 4;
    UIColor *face = [UIColor colorWithRed:0.80 green:0.58 blue:0.44 alpha:1];
    UIColor *shirt = NCLRAccent();
    UIColor *trousers = [UIColor colorWithRed:0.19 green:0.28 blue:0.40 alpha:1];
    [self boxWithAtlas:skin uv:CGPointMake(0,0) size:SCNVector3Make(8,8,8)
              position:SCNVector3Make(0,12,0) atlasHeight:height color:face];
    [self boxWithAtlas:skin uv:CGPointMake(16,16) size:SCNVector3Make(8,12,4)
              position:SCNVector3Make(0,2,0) atlasHeight:height color:shirt];
    [self boxWithAtlas:skin uv:CGPointMake(40,16) size:SCNVector3Make(arm,12,4)
              position:SCNVector3Make(-4-arm/2,2,0) atlasHeight:height color:shirt];
    [self boxWithAtlas:skin uv:legacy ? CGPointMake(40,16) : CGPointMake(32,48) size:SCNVector3Make(arm,12,4)
              position:SCNVector3Make(4+arm/2,2,0) atlasHeight:height color:shirt];
    [self boxWithAtlas:skin uv:CGPointMake(0,16) size:SCNVector3Make(4,12,4)
              position:SCNVector3Make(-2,-10,0) atlasHeight:height color:trousers];
    [self boxWithAtlas:skin uv:legacy ? CGPointMake(0,16) : CGPointMake(16,48) size:SCNVector3Make(4,12,4)
              position:SCNVector3Make(2,-10,0) atlasHeight:height color:trousers];
    if (skin) {
        SCNNode *hat = [self boxWithAtlas:skin uv:CGPointMake(32,0) size:SCNVector3Make(8,8,8)
              position:SCNVector3Make(0,12,0) atlasHeight:height color:UIColor.clearColor];
        hat.scale = SCNVector3Make(1.10,1.10,1.10);
    }
    if (cape) {
        SCNNode *cloth = [self boxWithAtlas:cape uv:CGPointZero size:SCNVector3Make(10,16,1)
              position:SCNVector3Make(0,-0.4,-3.0) atlasHeight:32 color:NCLRAccent()];
        cloth.eulerAngles = SCNVector3Make(0.14,0,0);
    }
    if (!UIAccessibilityIsReduceMotionEnabled()) {
        SCNAction *up = [SCNAction moveByX:0 y:0.45 z:0 duration:1.6];
        up.timingMode = SCNActionTimingModeEaseInEaseOut;
        [_model runAction:[SCNAction repeatActionForever:[SCNAction sequence:@[up, up.reversedAction]]]];
    }
}
@end

static NSString * const kNCLRAgreementAcceptedKey = @"cn.mcfhm.launcher.agreement.accepted";
static NSString * const kNCLRAgreementVersionKey = @"cn.mcfhm.launcher.agreement.version";
static NSString * const kNCLRAgreementVersion = @"2026-11-26";

static UIButton *NCLRAgreementButton(NSString *title, UIColor *background, UIColor *foreground) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:foreground forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    button.backgroundColor = background;
    button.layer.cornerRadius = 8.0;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.heightAnchor constraintEqualToConstant:46.0].active = YES;
    return button;
}

@interface NCLRAgreementController : UIViewController
+ (BOOL)hasAcceptedAgreement;
+ (BOOL)presentIfNeededFrom:(UIViewController *)presenter;
@end

@implementation NCLRAgreementController {
    NSLayoutConstraint *_textHeight;
}

+ (BOOL)hasAcceptedAgreement {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    return [defaults boolForKey:kNCLRAgreementAcceptedKey] &&
        [[defaults stringForKey:kNCLRAgreementVersionKey] isEqualToString:kNCLRAgreementVersion];
}

+ (BOOL)presentIfNeededFrom:(UIViewController *)presenter {
    if (presenter == nil || [self hasAcceptedAgreement]) return NO;
    UIViewController *host = presenter;
    while (host.presentedViewController != nil) {
        if ([host.presentedViewController isKindOfClass:NCLRAgreementController.class]) return NO;
        host = host.presentedViewController;
    }
    if ([host isKindOfClass:UIAlertController.class]) return NO;
    NCLRAgreementController *controller = [[NCLRAgreementController alloc] init];
    controller.modalPresentationStyle = UIModalPresentationOverFullScreen;
    controller.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [host presentViewController:controller animated:YES completion:nil];
    return YES;
}

- (NSString *)agreementText {
    NSString *path = [NSBundle.mainBundle pathForResource:@"Agreement" ofType:@"txt"];
    NSString *text = path.length > 0
        ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] : nil;
    if (text.length > 0) return text;
    return @"繁花梦启动器用户协议（完整版）\n\n"
        "使用本软件前，请阅读完整协议：https://mc.mcfhm.cn/terms.html\n"
        "隐私政策：https://mc.mcfhm.cn/privacy.html\n\n"
        "继续使用即表示你已阅读并同意上述条款。";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.74];
    self.view.accessibilityViewIsModal = YES;

    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = NCLRSurface();
    card.layer.cornerRadius = 18.0;
    card.clipsToBounds = YES;
    [self.view addSubview:card];

    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = @"繁花梦启动器 用户协议（完整版）";
    title.font = [UIFont systemFontOfSize:18.0 weight:UIFontWeightBold];
    title.textColor = NCLRColor(0.96, 0.96, 0.96, 1.0);
    title.numberOfLines = 0;
    [card addSubview:title];

    UILabel *subtitle = [UILabel new];
    subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    subtitle.text = @"最后更新：2026-11-26 · 首次使用前请完整阅读";
    subtitle.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    subtitle.textColor = FHMSecondaryText();
    [card addSubview:subtitle];

    UIView *textCard = [[UIView alloc] init];
    textCard.translatesAutoresizingMaskIntoConstraints = NO;
    textCard.backgroundColor = NCLRRaisedSurface();
    textCard.layer.cornerRadius = 12.0;
    textCard.clipsToBounds = YES;
    [card addSubview:textCard];

    UITextView *textView = [[UITextView alloc] init];
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    textView.editable = NO;
    textView.selectable = YES;
    textView.backgroundColor = UIColor.clearColor;
    textView.showsVerticalScrollIndicator = YES;
    textView.alwaysBounceVertical = YES;
    textView.textContainerInset = UIEdgeInsetsMake(6.0, 4.0, 6.0, 4.0);
    NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.lineSpacing = 5.0;
    textView.attributedText = [[NSAttributedString alloc] initWithString:[self agreementText] attributes:@{
        NSFontAttributeName : [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular],
        NSForegroundColorAttributeName : FHMSecondaryText(),
        NSParagraphStyleAttributeName : paragraph,
    }];
    [textCard addSubview:textView];

    UIButton *accept = NCLRAgreementButton(@"同意并继续", NCLRAccent(), UIColor.whiteColor);
    [accept addTarget:self action:@selector(acceptTapped) forControlEvents:UIControlEventTouchUpInside];

    UIButton *privacy = NCLRAgreementButton(@"隐私政策", NCLRRaisedSurface(),
                                            NCLRColor(0.94, 0.94, 0.94, 1.0));
    [privacy addTarget:self action:@selector(privacyTapped) forControlEvents:UIControlEventTouchUpInside];

    UIButton *decline = NCLRAgreementButton(@"不同意", NCLRRaisedSurface(),
                                            NCLRColor(0.94, 0.94, 0.94, 1.0));
    [decline addTarget:self action:@selector(declineTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *minor = [[UIStackView alloc] initWithArrangedSubviews:@[privacy, decline]];
    minor.axis = UILayoutConstraintAxisHorizontal;
    minor.spacing = 10.0;
    minor.distribution = UIStackViewDistributionFillEqually;

    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[accept, minor]];
    actions.translatesAutoresizingMaskIntoConstraints = NO;
    actions.axis = UILayoutConstraintAxisVertical;
    actions.spacing = 10.0;
    [card addSubview:actions];

    _textHeight = [textCard.heightAnchor constraintEqualToConstant:320.0];
    NSLayoutConstraint *wide = [card.widthAnchor constraintEqualToAnchor:self.view.widthAnchor constant:-36.0];
    wide.priority = 750.0;
    NSLayoutConstraint *centerY = [card.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor];
    centerY.priority = 750.0;
    [NSLayoutConstraint activateConstraints:@[
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:18.0],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-18.0],
        [card.widthAnchor constraintLessThanOrEqualToConstant:620.0],
        wide,
        [card.topAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:16.0],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-16.0],
        centerY,
        [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24.0],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24.0],
        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:22.0],
        [subtitle.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [subtitle.trailingAnchor constraintLessThanOrEqualToAnchor:title.trailingAnchor],
        [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:6.0],
        [textCard.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [textCard.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [textCard.topAnchor constraintEqualToAnchor:subtitle.bottomAnchor constant:14.0],
        _textHeight,
        [textView.leadingAnchor constraintEqualToAnchor:textCard.leadingAnchor constant:8.0],
        [textView.trailingAnchor constraintEqualToAnchor:textCard.trailingAnchor constant:-8.0],
        [textView.topAnchor constraintEqualToAnchor:textCard.topAnchor constant:8.0],
        [textView.bottomAnchor constraintEqualToAnchor:textCard.bottomAnchor constant:-8.0],
        [actions.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [actions.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [actions.topAnchor constraintEqualToAnchor:textCard.bottomAnchor constant:14.0],
        [actions.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20.0],
    ]];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (_textHeight != nil) {
        CGFloat available = self.view.bounds.size.height - 300.0;
        _textHeight.constant = MAX(180.0, MIN(400.0, available));
    }
}

- (void)acceptTapped {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setBool:YES forKey:kNCLRAgreementAcceptedKey];
    [defaults setObject:kNCLRAgreementVersion forKey:kNCLRAgreementVersionKey];
    [defaults synchronize];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)declineTapped {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"不同意用户协议"
                         message:@"不同意将无法使用繁花梦启动器。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"继续阅读" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"退出应用" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) { exit(0); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)privacyTapped {
    NSURL *url = [NSURL URLWithString:@"https://mc.mcfhm.cn/privacy.html"];
    if (url == nil) return;
    SFSafariViewController *safari = [[SFSafariViewController alloc] initWithURL:url];
    [self presentViewController:safari animated:YES completion:nil];
}

@end

#pragma mark - Version gate

/// 版本闸门。以 /api/config 的 ios 频道为准：
///   · 系统低于 minOs → 拦住，提示升级系统；
///   · 当前版本低于 minVersion，或 forceUpdate 且低于 latestVersion → 拦住，只给「去更新」。
/// 低于 latestVersion 但没到强更门槛时不算拦截，主页用一条可点的提示条提醒。
@interface NCLRUpdateGate : NSObject
+ (BOOL)presentIfNeededFrom:(UIViewController *)presenter;
@end

@implementation NCLRUpdateGate
+ (BOOL)presentIfNeededFrom:(UIViewController *)presenter {
    FHMApi *api = FHMApi.shared;
    BOOL systemTooOld = [api iosSystemUnsupported];
    BOOL updateRequired = [api iosUpdateRequired];
    if (!systemTooOld && !updateRequired) return NO;
    if (presenter == nil || presenter.viewIfLoaded.window == nil) return YES;
    // 已经有一个弹窗挂着（可能是上一次的闸门）就不再叠一层。
    UIViewController *host = presenter;
    while (host.presentedViewController != nil) {
        if ([host.presentedViewController isKindOfClass:UIAlertController.class]) return YES;
        host = host.presentedViewController;
    }
    NSString *title = systemTooOld ? @"系统版本过低" : @"需要更新";
    NSString *message = nil;
    if (systemTooOld) {
        message = [NSString stringWithFormat:
            @"繁花梦启动器需要 iOS/iPadOS %@ 或更高版本，当前系统是 %@。",
            api.iosMinOs, UIDevice.currentDevice.systemVersion];
    } else {
        message = [api iosUpdateSummary];
        if (api.iosMinVersion.length > 0) {
            message = [message stringByAppendingFormat:@"\n\n最低支持版本 %@。", api.iosMinVersion];
        }
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    if (systemTooOld) {
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                                  style:UIAlertActionStyleDefault handler:nil]];
    } else {
        // 强制更新时只留「去更新」，点掉就直接打开下载页；没更新完下次启动还会拦。
        [alert addAction:[UIAlertAction actionWithTitle:@"去更新"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [[UIApplication sharedApplication] openURL:[api iosUpdateURL]
                                               options:@{}
                                     completionHandler:nil];
        }]];
    }
    [host presentViewController:alert animated:YES completion:nil];
    return YES;
}
@end

#pragma mark - 公告弹窗

/// 公告指纹：标题 + 级别 + 正文 + 链接 + updatedAt。
/// 与 Win 版 Services/AnnouncementGate.cs 的 BuildKey 同一口径：
/// 服务端每次保存都会刷新 updatedAt，同一份内容只弹一次。
static NSString *FHMAnnouncementFingerprint(NSDictionary *info) {
    if (![info isKindOfClass:NSDictionary.class]) return @"";
    NSString *raw = [NSString stringWithFormat:@"%@\n%@\n%@\n%@\n%@\n%@",
        FHMTrimmed(FHMString(info[@"title"]) ?: @""),
        [FHMTrimmed(FHMString(info[@"level"]) ?: @"") lowercaseString],
        FHMString(info[@"body"]) ?: @"",
        FHMTrimmed(FHMString(info[@"linkText"]) ?: @""),
        FHMTrimmed(FHMString(info[@"linkUrl"]) ?: @""),
        FHMTrimmed(FHMString(info[@"updatedAt"]) ?: @"")];
    NSData *data = [raw dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

static NSString *const kFHMAnnouncementConfirmedKey = @"cn.mcfhm.launcher.announcement.confirmed";

@interface FHMAnnouncementController : UIViewController
@property (nonatomic, copy) NSDictionary *info;
@property (nonatomic, copy) NSString *fingerprint;
- (instancetype)initWithInfo:(NSDictionary *)info key:(NSString *)key;
@end

@implementation FHMAnnouncementController

- (instancetype)initWithInfo:(NSDictionary *)info key:(NSString *)key {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _info = [info copy];
        _fingerprint = [key copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.42];

    NSDictionary *info = self.info;
    NSString *title = FHMTrimmed(FHMString(info[@"title"]) ?: @"");
    if (title.length == 0) title = @"服务器公告";
    NSString *level = FHMTrimmed(FHMString(info[@"level"]) ?: @"");
    NSString *body = FHMString(info[@"body"]) ?: @"";
    NSString *linkURL = FHMTrimmed(FHMString(info[@"linkUrl"]) ?: @"");
    NSString *linkText = FHMTrimmed(FHMString(info[@"linkText"]) ?: @"");
    NSString *updatedAt = FHMTrimmed(FHMString(info[@"updatedAt"]) ?: @"");
    UIColor *accent = FHMAnnouncementAccent(level);

    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = NCLRSurface();
    card.layer.cornerRadius = 18.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = NCLRBorder().CGColor;
    card.layoutMargins = UIEdgeInsetsMake(22.0, 26.0, 22.0, 26.0);
    card.clipsToBounds = YES;
    [self.view addSubview:card];
    NSLayoutConstraint *cardWidth = [card.widthAnchor constraintEqualToConstant:360.0];
    cardWidth.priority = UILayoutPriorityDefaultHigh;
    cardWidth.active = YES;

    // 级别徽章：与 Win AnnouncementWindow 的 LevelBadge 同规格（8 圆角、9/4 内边距、12 号半粗）。
    NSString *badgeText = @"公告";
    if ([level.lowercaseString isEqualToString:@"urgent"]) badgeText = @"紧急";
    else if ([level.lowercaseString isEqualToString:@"warning"]) badgeText = @"重要";
    UIView *badge = [[UIView alloc] init];
    badge.translatesAutoresizingMaskIntoConstraints = NO;
    badge.backgroundColor = FHMAnnouncementSurfaceForLevel(level);
    badge.layer.cornerRadius = 8.0;
    UILabel *badgeLabel = [[UILabel alloc] init];
    badgeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    badgeLabel.text = badgeText;
    badgeLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    badgeLabel.textColor = accent;
    [badge addSubview:badgeLabel];
    [NSLayoutConstraint activateConstraints:@[
        [badgeLabel.leadingAnchor constraintEqualToAnchor:badge.leadingAnchor constant:9.0],
        [badgeLabel.trailingAnchor constraintEqualToAnchor:badge.trailingAnchor constant:-9.0],
        [badgeLabel.topAnchor constraintEqualToAnchor:badge.topAnchor constant:4.0],
        [badgeLabel.bottomAnchor constraintEqualToAnchor:badge.bottomAnchor constant:-4.0],
    ]];
    [card addSubview:badge];

    // 标题与徽章同一行；Win 版上限两行。
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:20.0 weight:UIFontWeightBold];
    titleLabel.textColor = FHMTextPrimary();
    titleLabel.numberOfLines = 2;
    [card addSubview:titleLabel];

    // 元信息：发布于 2026-12-01 00:42；解析不出来退回「来自繁花梦服务器」。
    UILabel *metaLabel = [[UILabel alloc] init];
    metaLabel.translatesAutoresizingMaskIntoConstraints = NO;
    metaLabel.text = FHMAnnouncementMeta(updatedAt);
    metaLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    metaLabel.textColor = FHMTextTertiary();
    metaLabel.numberOfLines = 1;
    [card addSubview:metaLabel];

    // 正文卡片：与 Win 的正文区同规格（SoftBgAlt 底、Border 1px、12 圆角、18/16 内边距）。
    UITextView *bodyView = [[UITextView alloc] init];
    bodyView.translatesAutoresizingMaskIntoConstraints = NO;
    bodyView.backgroundColor = NCLRSunkenSurface();
    bodyView.layer.cornerRadius = 12.0;
    bodyView.layer.borderWidth = 1.0;
    bodyView.layer.borderColor = NCLRBorder().CGColor;
    bodyView.textContainerInset = UIEdgeInsetsMake(16, 18, 16, 18);
    bodyView.editable = NO;
    bodyView.selectable = YES;
    bodyView.scrollEnabled = YES;
    bodyView.showsVerticalScrollIndicator = YES;
    bodyView.font = [UIFont systemFontOfSize:13.0];
    bodyView.textColor = FHMSecondaryText();
    bodyView.text = body.length > 0 ? body : @"（公告内容为空）";
    [card addSubview:bodyView];

    // 链接面板：左侧「相关链接 + 地址」，右侧主色按钮。
    UIView *linkPanel = nil;
    if (linkURL.length > 0) {
        linkPanel = [[UIView alloc] init];
        linkPanel.translatesAutoresizingMaskIntoConstraints = NO;
        linkPanel.backgroundColor = NCLRSidebarSelectionColor();
        linkPanel.layer.cornerRadius = 12.0;
        [card addSubview:linkPanel];

        UILabel *linkCaption = [[UILabel alloc] init];
        linkCaption.translatesAutoresizingMaskIntoConstraints = NO;
        linkCaption.text = @"相关链接";
        linkCaption.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
        linkCaption.textColor = FHMTextTertiary();
        [linkPanel addSubview:linkCaption];

        UILabel *linkURLView = [[UILabel alloc] init];
        linkURLView.translatesAutoresizingMaskIntoConstraints = NO;
        linkURLView.text = linkURL;
        linkURLView.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
        linkURLView.textColor = NCLRAccent();
        linkURLView.lineBreakMode = NSLineBreakByTruncatingMiddle;
        linkURLView.numberOfLines = 1;
        [linkPanel addSubview:linkURLView];

        UIButton *linkButton = [UIButton buttonWithType:UIButtonTypeSystem];
        linkButton.translatesAutoresizingMaskIntoConstraints = NO;
        [linkButton setTitle:(linkText.length > 0 ? linkText : @"查看详情") forState:UIControlStateNormal];
        linkButton.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        [linkButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        linkButton.backgroundColor = NCLRAccent();
        linkButton.layer.cornerRadius = 8.0;
        linkButton.contentEdgeInsets = UIEdgeInsetsMake(9, 14, 9, 14);
        [linkButton addTarget:self action:@selector(openLink) forControlEvents:UIControlEventTouchUpInside];
        [linkPanel addSubview:linkButton];

        [NSLayoutConstraint activateConstraints:@[
            [linkCaption.leadingAnchor constraintEqualToAnchor:linkPanel.leadingAnchor constant:16.0],
            [linkCaption.topAnchor constraintEqualToAnchor:linkPanel.topAnchor constant:12.0],
            [linkURLView.leadingAnchor constraintEqualToAnchor:linkCaption.leadingAnchor],
            [linkURLView.topAnchor constraintEqualToAnchor:linkCaption.bottomAnchor constant:2.0],
            [linkURLView.trailingAnchor constraintLessThanOrEqualToAnchor:linkButton.leadingAnchor constant:-12.0],
            [linkURLView.bottomAnchor constraintEqualToAnchor:linkPanel.bottomAnchor constant:-12.0],
            [linkButton.trailingAnchor constraintEqualToAnchor:linkPanel.trailingAnchor constant:-16.0],
            [linkButton.centerYAnchor constraintEqualToAnchor:linkPanel.centerYAnchor],
        ]];
    }

    // 底部一行：左侧提示、右侧确认，与 Win 的 FooterText + ConfirmButton 对齐。
    UILabel *footerLabel = [[UILabel alloc] init];
    footerLabel.translatesAutoresizingMaskIntoConstraints = NO;
    footerLabel.text = [level.lowercaseString isEqualToString:@"urgent"]
        ? @"请阅读后点击「我知道了」继续" : @"关闭后可在主页公告栏再次查看";
    footerLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    footerLabel.textColor = FHMTextTertiary();
    footerLabel.numberOfLines = 2;
    [card addSubview:footerLabel];

    UIButton *confirm = [UIButton buttonWithType:UIButtonTypeSystem];
    confirm.translatesAutoresizingMaskIntoConstraints = NO;
    [confirm setTitle:@"我知道了" forState:UIControlStateNormal];
    confirm.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    [confirm setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    confirm.backgroundColor = NCLRAccent();
    confirm.layer.cornerRadius = 8.0;
    confirm.contentEdgeInsets = UIEdgeInsetsMake(0, 20, 0, 20);
    [confirm addTarget:self action:@selector(confirmTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:confirm];

    UILayoutGuide *margins = card.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:24.0],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-24.0],
        [card.widthAnchor constraintLessThanOrEqualToConstant:400.0],
        [card.topAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:24.0],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-24.0],

        // 徽章与标题同一行，徽章垂直居中。
        [badge.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [badge.centerYAnchor constraintEqualToAnchor:titleLabel.centerYAnchor],
        [titleLabel.leadingAnchor constraintEqualToAnchor:badge.trailingAnchor constant:10.0],
        [titleLabel.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [titleLabel.topAnchor constraintEqualToAnchor:margins.topAnchor],

        // 元信息。
        [metaLabel.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [metaLabel.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [metaLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:8.0],

        // 正文。
        [bodyView.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [bodyView.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [bodyView.topAnchor constraintEqualToAnchor:metaLabel.bottomAnchor constant:14.0],
        [bodyView.heightAnchor constraintGreaterThanOrEqualToConstant:72.0],
        [bodyView.heightAnchor constraintLessThanOrEqualToAnchor:self.view.heightAnchor multiplier:0.42],

        // 底部提示与确认按钮同一行。
        [footerLabel.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [footerLabel.centerYAnchor constraintEqualToAnchor:confirm.centerYAnchor],
        [footerLabel.trailingAnchor constraintLessThanOrEqualToAnchor:confirm.leadingAnchor constant:-12.0],
        [confirm.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [confirm.heightAnchor constraintEqualToConstant:40.0],
        [confirm.widthAnchor constraintGreaterThanOrEqualToConstant:96.0],
        [confirm.bottomAnchor constraintEqualToAnchor:margins.bottomAnchor],
    ]];
    if (linkPanel != nil) {
        [NSLayoutConstraint activateConstraints:@[
            [linkPanel.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
            [linkPanel.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
            [linkPanel.topAnchor constraintEqualToAnchor:bodyView.bottomAnchor constant:12.0],
        ]];
        [confirm.topAnchor constraintEqualToAnchor:linkPanel.bottomAnchor constant:18.0].active = YES;
    } else {
        [confirm.topAnchor constraintEqualToAnchor:bodyView.bottomAnchor constant:18.0].active = YES;
    }
}

- (void)openLink {
    NSString *linkURL = FHMTrimmed(FHMString(self.info[@"linkUrl"]) ?: @"");
    NSURL *url = [NSURL URLWithString:linkURL];
    if (url != nil && ([url.scheme.lowercaseString isEqualToString:@"http"] ||
                       [url.scheme.lowercaseString isEqualToString:@"https"])) {
        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
    }
}

- (void)confirmTapped {
    if (self.fingerprint.length > 0) {
        [NSUserDefaults.standardUserDefaults setObject:self.fingerprint
                                                forKey:kFHMAnnouncementConfirmedKey];
    }
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

/// 公告闸门：同一份公告确认后不再弹；协议没同意时先不弹，等协议收起后那一轮再判。
@interface FHMAnnouncementGate : NSObject
+ (void)presentIfNeededFrom:(UIViewController *)presenter info:(NSDictionary *)info;
@end

@implementation FHMAnnouncementGate
+ (void)presentIfNeededFrom:(UIViewController *)presenter info:(NSDictionary *)info {
    if (presenter == nil || ![info isKindOfClass:NSDictionary.class]) return;
    if (presenter.viewIfLoaded.window == nil) return;
    if (![NCLRAgreementController hasAcceptedAgreement]) return;
    NSString *key = FHMAnnouncementFingerprint(info);
    if (key.length == 0) return;
    NSString *confirmed = [NSUserDefaults.standardUserDefaults stringForKey:kFHMAnnouncementConfirmedKey];
    if ([confirmed isEqualToString:key]) return;

    UIViewController *host = presenter;
    while (host.presentedViewController != nil) {
        if ([host.presentedViewController isKindOfClass:FHMAnnouncementController.class]) return;
        if ([host.presentedViewController isKindOfClass:UIAlertController.class]) return;
        host = host.presentedViewController;
    }
    FHMAnnouncementController *controller =
        [[FHMAnnouncementController alloc] initWithInfo:info key:key];
    controller.modalPresentationStyle = UIModalPresentationOverFullScreen;
    controller.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [host presentViewController:controller animated:YES completion:nil];
}
@end

@interface NCLRHomeController : NCLRPageController
@property (nonatomic, strong) UILabel *prepareStatusLabel;
@property (nonatomic, strong) UIButton *launchButton;
@property (nonatomic, strong) UIButton *cancelLaunchDownload;
@property (nonatomic, strong) UIProgressView *launchProgress;
@property (nonatomic, strong) UIControl *updateBanner;
@property (nonatomic, strong) UILabel *updateBannerLabel;
@property (nonatomic) BOOL checkingAccount;
@property (nonatomic) BOOL joinVerified;
@property (nonatomic) BOOL banChecked;
@property (nonatomic, strong) UIView *announcementCard;
@property (nonatomic, strong) UILabel *announcementTitleLabel;
@property (nonatomic, strong) UILabel *announcementBodyLabel;
@property (nonatomic, strong) UIButton *announcementLinkButton;
@property (nonatomic, copy) NSString *announcementLinkURL;
@property (nonatomic, strong) UILabel *serverTitleLabel;
@property (nonatomic, strong) UILabel *serverAddressLabel;
@property (nonatomic, strong) UILabel *serverStateLabel;
@property (nonatomic, strong) UIView *serverStatusDot;
@property (nonatomic, strong) UILabel *onlineValueLabel;
@property (nonatomic, strong) UILabel *onlineMaxLabel;
@property (nonatomic, strong) UILabel *playtimeValueLabel;
@property (nonatomic, strong) UILabel *latencyValueLabel;
@property (nonatomic, strong) UILabel *latencyUnitLabel;
@property (nonatomic, strong) UILabel *worldHeaderLabel;
@property (nonatomic, strong) UIStackView *worldStack;
@property (nonatomic, strong) UIStackView *changelogStack;
@property (nonatomic, strong) NSTimer *endpointTimer;
@property (nonatomic, assign) NSInteger endpointTick;
- (UIView *)worldHeaderRow;
- (UIView *)worldRowWithValues:(NSArray *)values showsDivider:(BOOL)showsDivider;
- (void)pollServer:(NSTimer *)timer;
- (void)refreshUpdateBanner;
- (void)updateBannerTapped;
@end

@implementation NCLRHomeController
- (void)loadStage:(NCLRPlayerStage *)stage appearance:(NSDictionary *)profile {
    NSDictionary *skin = NCLRActiveTexture(profile, @"skins");
    NSDictionary *cape = NCLRActiveTexture(profile, @"capes");
    BOOL slim = [NCLRString(skin[@"variant"]).lowercaseString isEqualToString:@"slim"];
    __block UIImage *skinImage = nil;
    __block UIImage *capeImage = nil;
    dispatch_group_t textures = dispatch_group_create();
    dispatch_group_enter(textures);
    NCLRFetchTexture(skin, ^(UIImage *image) { skinImage = image; dispatch_group_leave(textures); });
    dispatch_group_enter(textures);
    NCLRFetchTexture(cape, ^(UIImage *image) { capeImage = image; dispatch_group_leave(textures); });
    dispatch_group_notify(textures, dispatch_get_main_queue(), ^{
        if (![NCLRAuth.shared.uuid isEqualToString:profile[@"id"]]) return;
        NSString *uuid = profile[@"id"];
        NSString *skinPath = NCLRTextureCache(uuid, @"skin.png");
        NSString *capePath = NCLRTextureCache(uuid, @"cape.png");
        if (skinPath && skinImage) [UIImagePNGRepresentation(skinImage) writeToFile:skinPath atomically:YES];
        if (capePath && capeImage) [UIImagePNGRepresentation(capeImage) writeToFile:capePath atomically:YES];
        if (capePath && !cape) [NSFileManager.defaultManager removeItemAtPath:capePath error:nil];
        [stage showSkin:skinImage cape:capeImage slim:slim];
    });
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self setupPage];
    FHMApi *api = FHMApi.shared;

    [self.stack addArrangedSubview:[self headerWithTitle:@"主页"
                                                subtitle:@"繁花梦 · Minecraft 26.3"
                                             actionTitle:nil action:nil]];

    // 公告条：单行横排（标题 · 正文 · 右侧链接），与 Win HomeView 的 AnnouncementBar 一致。
    UIView *announcementCard = [self card];
    announcementCard.backgroundColor = FHMAnnouncementSurface();
    announcementCard.layer.cornerRadius = 10.0;
    UILabel *announcementTitle = [self label:@"公告" size:12.5 weight:UIFontWeightSemibold
                                        color:NCLRAccent()];
    [announcementTitle setContentHuggingPriority:UILayoutPriorityRequired
                                         forAxis:UILayoutConstraintAxisHorizontal];
    [announcementTitle setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                       forAxis:UILayoutConstraintAxisHorizontal];
    UILabel *announcementBody = [self label:@"" size:12.5 weight:UIFontWeightRegular
                                       color:FHMSecondaryText()];
    announcementBody.numberOfLines = 2;
    [announcementBody setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                      forAxis:UILayoutConstraintAxisHorizontal];
    UIButton *announcementLink = [UIButton buttonWithType:UIButtonTypeSystem];
    [announcementLink setTitle:@"查看详情 ›" forState:UIControlStateNormal];
    announcementLink.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    [announcementLink setTitleColor:NCLRAccent() forState:UIControlStateNormal];
    announcementLink.translatesAutoresizingMaskIntoConstraints = NO;
    announcementLink.hidden = YES;
    [announcementLink setContentHuggingPriority:UILayoutPriorityRequired
                                        forAxis:UILayoutConstraintAxisHorizontal];
    [announcementLink setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                      forAxis:UILayoutConstraintAxisHorizontal];
    [announcementLink addTarget:self action:@selector(openAnnouncementLink)
                forControlEvents:UIControlEventTouchUpInside];
    [announcementCard addSubview:announcementTitle];
    [announcementCard addSubview:announcementBody];
    [announcementCard addSubview:announcementLink];
    [NSLayoutConstraint activateConstraints:@[
        [announcementTitle.leadingAnchor constraintEqualToAnchor:announcementCard.leadingAnchor constant:16.0],
        [announcementTitle.centerYAnchor constraintEqualToAnchor:announcementCard.centerYAnchor],
        [announcementBody.leadingAnchor constraintEqualToAnchor:announcementTitle.trailingAnchor constant:10.0],
        [announcementBody.topAnchor constraintEqualToAnchor:announcementCard.topAnchor constant:12.0],
        [announcementBody.bottomAnchor constraintEqualToAnchor:announcementCard.bottomAnchor constant:-12.0],
        [announcementLink.leadingAnchor constraintEqualToAnchor:announcementBody.trailingAnchor constant:12.0],
        [announcementLink.trailingAnchor constraintEqualToAnchor:announcementCard.trailingAnchor constant:-16.0],
        [announcementLink.centerYAnchor constraintEqualToAnchor:announcementCard.centerYAnchor],
    ]];
    announcementCard.hidden = YES;
    self.announcementCard = announcementCard;
    self.announcementTitleLabel = announcementTitle;
    self.announcementBodyLabel = announcementBody;
    self.announcementLinkButton = announcementLink;
    [self.stack addArrangedSubview:announcementCard];

    // 服务器信息带：金苹果图标、标题、地址/版本、状态点、快速启动。
    UIView *serverCard = [self card];
    serverCard.backgroundColor = NCLRSurface();
    UITapGestureRecognizer *copyTap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                              action:@selector(handleServerCardTap:)];
    copyTap.numberOfTapsRequired = 1;
    copyTap.cancelsTouchesInView = NO;
    [serverCard addGestureRecognizer:copyTap];

    UIView *serverBadge = [[UIView alloc] init];
    serverBadge.translatesAutoresizingMaskIntoConstraints = NO;
    serverBadge.backgroundColor = NCLRDarkMode
        ? NCLRColor(0.165, 0.141, 0.094, 1.0) : NCLRColor(0.984, 0.957, 0.886, 1.0);
    serverBadge.layer.cornerRadius = 11.0;
    serverBadge.layer.borderWidth = 1.0;
    serverBadge.layer.borderColor = (NCLRDarkMode
        ? NCLRColor(0.290, 0.239, 0.110, 1.0) : NCLRColor(0.941, 0.886, 0.737, 1.0)).CGColor;
    [serverCard addSubview:serverBadge];

    UIImage *brandImage = [UIImage imageNamed:@"BrandIcon"];
    UIImageView *brandView = [[UIImageView alloc] initWithImage:brandImage];
    brandView.translatesAutoresizingMaskIntoConstraints = NO;
    brandView.contentMode = UIViewContentModeScaleAspectFit;
    brandView.hidden = brandImage == nil;
    [serverBadge addSubview:brandView];
    UILabel *brandFallback = [self label:@"繁" size:18.0 weight:UIFontWeightBold
                                    color:(NCLRDarkMode ? NCLRColor(0.95, 0.72, 0.25, 1.0)
                                                        : NCLRColor(0.55, 0.42, 0.08, 1.0))];
    brandFallback.textAlignment = NSTextAlignmentCenter;
    brandFallback.hidden = brandImage != nil;
    [serverBadge addSubview:brandFallback];

    UILabel *serverTitle = [self label:[api serverTitle] size:17.0 weight:UIFontWeightSemibold
                                  color:NCLRColor(1.0, 1.0, 1.0, 1.0)];
    serverTitle.lineBreakMode = NSLineBreakByTruncatingTail;
    self.serverTitleLabel = serverTitle;
    UILabel *serverDetail = [self label:[NSString stringWithFormat:@"%@ · %@",
        [api serverAddressDisplay], [api serverVersionText]]
                                   size:11.5 weight:UIFontWeightRegular
                                  color:NCLRColor(0.62, 0.62, 0.62, 1.0)];
    serverDetail.lineBreakMode = NSLineBreakByTruncatingTail;
    self.serverAddressLabel = serverDetail;
    UIStackView *serverTitles = [[UIStackView alloc] initWithArrangedSubviews:@[serverTitle, serverDetail]];
    serverTitles.axis = UILayoutConstraintAxisVertical;
    serverTitles.spacing = 4.0;
    serverTitles.translatesAutoresizingMaskIntoConstraints = NO;
    [serverCard addSubview:serverTitles];

    UIView *statusDot = [[UIView alloc] init];
    statusDot.translatesAutoresizingMaskIntoConstraints = NO;
    statusDot.backgroundColor = FHMWarning();
    statusDot.layer.cornerRadius = 3.0;
    self.serverStatusDot = statusDot;
    UILabel *serverState = [self label:@"离线" size:11.5 weight:UIFontWeightSemibold
                                  color:FHMWarning()];
    self.serverStateLabel = serverState;
    UIStackView *statusRow = [[UIStackView alloc] initWithArrangedSubviews:@[statusDot, serverState]];
    statusRow.axis = UILayoutConstraintAxisHorizontal;
    statusRow.spacing = 4.0;
    statusRow.alignment = UIStackViewAlignmentCenter;
    [statusDot.widthAnchor constraintEqualToConstant:6.0].active = YES;
    [statusDot.heightAnchor constraintEqualToConstant:6.0].active = YES;

    UIButton *launch = [self button:@"快速启动" action:@selector(launchTapped) primary:YES];
    launch.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    [launch.widthAnchor constraintGreaterThanOrEqualToConstant:96.0].active = YES;
    self.launchButton = launch;
    UIStackView *serverActions = [[UIStackView alloc] initWithArrangedSubviews:@[statusRow, launch]];
    serverActions.axis = UILayoutConstraintAxisVertical;
    serverActions.spacing = 7.0;
    serverActions.alignment = UIStackViewAlignmentTrailing;
    serverActions.translatesAutoresizingMaskIntoConstraints = NO;
    [serverCard addSubview:serverActions];

    [NSLayoutConstraint activateConstraints:@[
        [serverBadge.leadingAnchor constraintEqualToAnchor:serverCard.leadingAnchor constant:14.0],
        [serverBadge.centerYAnchor constraintEqualToAnchor:serverCard.centerYAnchor],
        [serverBadge.widthAnchor constraintEqualToConstant:44.0],
        [serverBadge.heightAnchor constraintEqualToConstant:44.0],
        [serverBadge.topAnchor constraintGreaterThanOrEqualToAnchor:serverCard.topAnchor constant:10.0],
        [serverBadge.bottomAnchor constraintLessThanOrEqualToAnchor:serverCard.bottomAnchor constant:-10.0],
        [brandView.centerXAnchor constraintEqualToAnchor:serverBadge.centerXAnchor],
        [brandView.centerYAnchor constraintEqualToAnchor:serverBadge.centerYAnchor],
        [brandView.widthAnchor constraintEqualToConstant:28.0],
        [brandView.heightAnchor constraintEqualToConstant:28.0],
        [brandFallback.leadingAnchor constraintEqualToAnchor:serverBadge.leadingAnchor],
        [brandFallback.trailingAnchor constraintEqualToAnchor:serverBadge.trailingAnchor],
        [brandFallback.centerYAnchor constraintEqualToAnchor:serverBadge.centerYAnchor],
        [serverTitles.leadingAnchor constraintEqualToAnchor:serverBadge.trailingAnchor constant:14.0],
        [serverTitles.centerYAnchor constraintEqualToAnchor:serverCard.centerYAnchor],
        [serverTitles.trailingAnchor constraintLessThanOrEqualToAnchor:serverActions.leadingAnchor constant:-12.0],
        [serverActions.trailingAnchor constraintEqualToAnchor:serverCard.trailingAnchor constant:-14.0],
        [serverActions.centerYAnchor constraintEqualToAnchor:serverCard.centerYAnchor],
        [serverActions.topAnchor constraintGreaterThanOrEqualToAnchor:serverCard.topAnchor constant:10.0],
        [serverActions.bottomAnchor constraintLessThanOrEqualToAnchor:serverCard.bottomAnchor constant:-10.0],
    ]];
    [self.stack addArrangedSubview:serverCard];
    [self.stack setCustomSpacing:18.0 afterView:serverCard];

    // 有新版但不强制时，用一条可点的提示条放在启动条上方，别打断玩家。
    // 用 UIControl 套 UILabel 而不是 UIButton：按钮的 contentEdgeInsets 在 iOS 15 起废弃。
    UIControl *updateBanner = [[UIControl alloc] init];
    updateBanner.backgroundColor = FHMAnnouncementSurface();
    updateBanner.layer.cornerRadius = 10.0;
    updateBanner.hidden = YES;
    updateBanner.accessibilityTraits = UIAccessibilityTraitButton;
    [updateBanner addTarget:self action:@selector(updateBannerTapped)
           forControlEvents:UIControlEventTouchUpInside];
    UILabel *updateBannerLabel = [self label:@"" size:12.5 weight:UIFontWeightSemibold
                                        color:NCLRAccent()];
    updateBannerLabel.translatesAutoresizingMaskIntoConstraints = NO;
    updateBannerLabel.numberOfLines = 0;
    updateBannerLabel.userInteractionEnabled = NO;
    [updateBanner addSubview:updateBannerLabel];
    [NSLayoutConstraint activateConstraints:@[
        [updateBannerLabel.leadingAnchor constraintEqualToAnchor:updateBanner.leadingAnchor constant:12.0],
        [updateBannerLabel.trailingAnchor constraintEqualToAnchor:updateBanner.trailingAnchor constant:-12.0],
        [updateBannerLabel.topAnchor constraintEqualToAnchor:updateBanner.topAnchor constant:9.0],
        [updateBannerLabel.bottomAnchor constraintEqualToAnchor:updateBanner.bottomAnchor constant:-9.0],
    ]];
    self.updateBanner = updateBanner;
    self.updateBannerLabel = updateBannerLabel;
    [self.stack addArrangedSubview:updateBanner];

    self.launchProgress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.launchProgress.progressTintColor = NCLRAccent();
    self.launchProgress.trackTintColor = NCLRRaisedSurface();
    self.launchProgress.hidden = YES;
    [self.stack addArrangedSubview:self.launchProgress];

    NSString *lastPrepareLine = NCLRResourcePreparer.shared.lastLine ?: @"";
    UILabel *hint = [self label:lastPrepareLine
                           size:12.0 weight:UIFontWeightMedium
                          color:NCLRColor(0.65, 0.65, 0.65, 1.0)];
    self.prepareStatusLabel = hint;
    hint.hidden = hint.text.length == 0;
    [self.stack addArrangedSubview:hint];

    self.cancelLaunchDownload = [self button:@"取消下载" action:@selector(cancelLaunchPreparation) primary:NO];
    self.cancelLaunchDownload.hidden = YES;
    [self.stack addArrangedSubview:self.cancelLaunchDownload];
    [self.stack setCustomSpacing:26.0 afterView:self.cancelLaunchDownload];

    // 数据：等宽三列，大号数值 + 单位，指标名另起一行。
    UIStackView *stats = [[UIStackView alloc] init];
    stats.axis = UILayoutConstraintAxisHorizontal;
    stats.spacing = 18.0;
    stats.distribution = UIStackViewDistributionFillEqually;
    stats.translatesAutoresizingMaskIntoConstraints = NO;
    NSArray *statTitles = @[@"在线玩家", @"全服累计游玩", @"服务器延迟"];
    for (NSUInteger i = 0; i < statTitles.count; i++) {
        UILabel *value = [self label:@"—" size:30.0 weight:UIFontWeightSemibold
                                color:NCLRColor(1.0, 1.0, 1.0, 1.0)];
        value.adjustsFontSizeToFitWidth = YES;
        value.minimumScaleFactor = 0.7;
        UIView *valueRow = nil;
        UILabel *unit = nil;
        if (i == 0) {
            unit = [self label:@"/ —" size:12.0 weight:UIFontWeightRegular
                           color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
            self.onlineValueLabel = value;
            self.onlineMaxLabel = unit;
        } else if (i == 1) {
            self.playtimeValueLabel = value;
        } else {
            unit = [self label:@"" size:12.0 weight:UIFontWeightRegular
                           color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
            self.latencyValueLabel = value;
            self.latencyUnitLabel = unit;
        }
        if (unit != nil) {
            UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[value, unit]];
            row.axis = UILayoutConstraintAxisHorizontal;
            row.spacing = 6.0;
            row.alignment = UIStackViewAlignmentLastBaseline;
            [row.heightAnchor constraintEqualToConstant:42.0].active = YES;
            valueRow = row;
        } else {
            [value.heightAnchor constraintEqualToConstant:42.0].active = YES;
            valueRow = value;
        }
        UILabel *caption = [self label:statTitles[i] size:11.5 weight:UIFontWeightRegular
                                   color:NCLRColor(0.55, 0.55, 0.55, 1.0)];
        UIStackView *column = [[UIStackView alloc] initWithArrangedSubviews:@[valueRow, caption]];
        column.axis = UILayoutConstraintAxisVertical;
        column.spacing = 8.0;
        [stats addArrangedSubview:column];
    }
    [self.stack addArrangedSubview:stats];
    [self.stack setCustomSpacing:26.0 afterView:stats];

    // 世界数据：表头 + 7 列等宽行，数值全部来自 /api/status。
    UILabel *worldHeader = [self label:@"世界数据" size:16.0 weight:UIFontWeightSemibold
                                   color:NCLRColor(1.0, 1.0, 1.0, 1.0)];
    self.worldHeaderLabel = worldHeader;
    UIView *divider = [[UIView alloc] init];
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    divider.backgroundColor = NCLRColor(0.20, 0.21, 0.24, 1.0);
    [divider.heightAnchor constraintEqualToConstant:0.5].active = YES;

    UIStackView *worldStack = [[UIStackView alloc] init];
    worldStack.axis = UILayoutConstraintAxisVertical;
    worldStack.spacing = 0.0;
    worldStack.translatesAutoresizingMaskIntoConstraints = NO;
    self.worldStack = worldStack;

    UIStackView *worldSection = [[UIStackView alloc] initWithArrangedSubviews:
        @[worldHeader, [self worldHeaderRow], divider, worldStack]];
    worldSection.axis = UILayoutConstraintAxisVertical;
    worldSection.spacing = 8.0;
    worldSection.translatesAutoresizingMaskIntoConstraints = NO;
    [self.stack addArrangedSubview:worldSection];

    // 更新日志铺在主页最下面，和 Win 版一样；设置页不再重复一份。
    [self.stack addArrangedSubview:[self changelogCard]];

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(prepareProgress:) name:NCLRPrepareProgressNotification object:nil];
    [center addObserver:self selector:@selector(prepareFinished:) name:NCLRPrepareFinishedNotification object:nil];
    [center addObserver:self selector:@selector(accountDidChange) name:NCLRAvatarUpdatedNotification object:nil];
    [self applyWorlds];
    [self refreshServerInfo];
    [self updateLaunchControlsAnimated:NO];
    // 用 block + 弱引用：target:self 的写法会让计时器强引用控制器，页面切走后
    // 控制器不释放，20 秒一轮的轮询会一直跑在后台。self 没了就把计时器停掉。
    __weak typeof(self) weakSelf = self;
    self.endpointTimer = [NSTimer scheduledTimerWithTimeInterval:20.0 repeats:YES
                                                          block:^(NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) {
            [timer invalidate];
            return;
        }
        [strongSelf pollServer:timer];
    }];
}

- (UIView *)changelogCard {
    UIView *card = [self card];
    UILabel *title = [self eyebrow:@"繁花更新日志"];
    UILabel *subtitle = [self label:@"与 Win 版共用 /api/config 的更新日志"
                                 size:11.0 weight:UIFontWeightRegular
                                color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
    UIStackView *timeline = [[UIStackView alloc] init];
    timeline.axis = UILayoutConstraintAxisVertical;
    timeline.spacing = 14.0;
    timeline.translatesAutoresizingMaskIntoConstraints = NO;
    self.changelogStack = timeline;
    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[title, subtitle, timeline]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 8.0;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
    ]];
    [self renderChangelogInto:timeline];
    return card;
}

- (void)renderChangelogInto:(UIStackView *)timeline {
    for (UIView *view in timeline.arrangedSubviews.copy) {
        [timeline removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    NSArray *releases = FHMApi.shared.changelogReleases;
    if (releases.count == 0) {
        [timeline addArrangedSubview:[self label:@"暂时没有更新日志"
                                             size:11.5 weight:UIFontWeightRegular
                                            color:NCLRColor(0.58, 0.58, 0.58, 1.0)]];
        return;
    }
    for (id item in releases) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *release = item;
        NSString *version = FHMString(release[@"version"]);
        if (version.length == 0) continue;
        NSString *date = FHMString(release[@"date"]);
        UILabel *versionLabel = [self label:version size:15.0 weight:UIFontWeightSemibold
                                       color:NCLRColor(1.0, 1.0, 1.0, 1.0)];
        UILabel *dateLabel = [self label:(date.length > 0 ? date : @"初始部署")
                                      size:11.5 weight:UIFontWeightRegular
                                     color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
        UIStackView *head = [[UIStackView alloc] initWithArrangedSubviews:@[versionLabel, dateLabel]];
        head.axis = UILayoutConstraintAxisHorizontal;
        head.spacing = 10.0;
        head.alignment = UIStackViewAlignmentCenter;

        id currentValue = release[@"current"];
        BOOL current = [currentValue isKindOfClass:NSNumber.class] && [currentValue boolValue];
        NSString *labelText = FHMString(release[@"label"]);
        if (!current && [labelText containsString:@"当前"]) current = YES;
        if (current) {
            UILabel *badge = [self label:@"当前" size:10.5 weight:UIFontWeightSemibold
                                     color:FHMSuccess()];
            badge.textAlignment = NSTextAlignmentCenter;
            badge.backgroundColor = [FHMSuccess() colorWithAlphaComponent:0.14];
            badge.layer.cornerRadius = 5.0;
            badge.clipsToBounds = YES;
            [badge.widthAnchor constraintEqualToConstant:36.0].active = YES;
            [badge.heightAnchor constraintEqualToConstant:18.0].active = YES;
            [head addArrangedSubview:badge];
        }

        UIStackView *releaseStack = [[UIStackView alloc] init];
        releaseStack.axis = UILayoutConstraintAxisVertical;
        releaseStack.spacing = 7.0;
        [releaseStack addArrangedSubview:head];
        id items = release[@"items"];
        if ([items isKindOfClass:NSArray.class]) {
            for (id entry in items) {
                if (![entry isKindOfClass:NSDictionary.class]) continue;
                NSDictionary *log = entry;
                NSString *text = FHMString(log[@"text"]);
                if (text.length == 0) continue;
                NSString *type = FHMString(log[@"type"]).lowercaseString;
                NSString *tagText = [type isEqualToString:@"add"] ? @"新增"
                    : ([type isEqualToString:@"fix"] ? @"修复" : @"调整");
                UIColor *tagColor = [type isEqualToString:@"add"] ? FHMSuccess()
                    : ([type isEqualToString:@"fix"] ? FHMWarning() : FHMTextTertiary());
                UILabel *tag = [self label:[NSString stringWithFormat:@"[%@]", tagText]
                                       size:10.5 weight:UIFontWeightSemibold color:tagColor];
                UILabel *body = [self label:text size:12.0 weight:UIFontWeightRegular
                                        color:NCLRColor(0.78, 0.78, 0.78, 1.0)];
                body.numberOfLines = 0;
                UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[tag, body]];
                row.axis = UILayoutConstraintAxisHorizontal;
                row.spacing = 8.0;
                row.alignment = UIStackViewAlignmentCenter;
                [tag.widthAnchor constraintGreaterThanOrEqualToConstant:36.0].active = YES;
                [releaseStack addArrangedSubview:row];
            }
        }
        [timeline addArrangedSubview:releaseStack];
    }
}

- (void)pollServer:(NSTimer *)timer {
    (void)timer;
    if (NCLRResourcePreparer.shared.preparing) return;
    __weak typeof(self) weakSelf = self;
    FHMApi *api = FHMApi.shared;
    // 状态 20 秒一轮；配置按 5 分钟（失败 1 分钟）节流，和 Win 版 MainWindow 一致。
    if ([api configRefreshDue]) {
        [api refreshConfig:^(BOOL ok) {
            (void)ok;
            [weakSelf applyConfig];
        }];
    }
    [api refreshStatus:^(BOOL ok) {
        (void)ok;
        [weakSelf applyConfig];
        [weakSelf applyStatus];
    }];
    self.endpointTick += 1;
    if (self.endpointTick % 3 == 0) [api refreshEndpoint];
}

- (UIView *)worldHeaderRow {
    NSArray *titles = @[@"世界", @"环境", @"玩家", @"天数", @"时间", @"天气", @"难度"];
    NSArray<NSNumber *> *weights = @[@2.0, @1.3, @0.8, @0.9, @0.9, @0.8, @0.8];
    CGFloat total = 7.5;
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [row.heightAnchor constraintEqualToConstant:24.0].active = YES;
    UILabel *previous = nil;
    for (NSUInteger i = 0; i < titles.count; i++) {
        UILabel *label = [self label:titles[i] size:11.5 weight:UIFontWeightRegular
                                color:NCLRColor(0.55, 0.55, 0.55, 1.0)];
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [label setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                             forAxis:UILayoutConstraintAxisHorizontal];
        [row addSubview:label];
        [label.centerYAnchor constraintEqualToAnchor:row.centerYAnchor].active = YES;
        [label.widthAnchor constraintEqualToAnchor:row.widthAnchor
            multiplier:weights[i].doubleValue / total].active = YES;
        if (previous == nil) {
            [label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor].active = YES;
        } else {
            [label.leadingAnchor constraintEqualToAnchor:previous.trailingAnchor].active = YES;
        }
        previous = label;
    }
    return row;
}

- (UIView *)worldRowWithValues:(NSArray *)values showsDivider:(BOOL)showsDivider {
    NSArray<NSNumber *> *weights = @[@2.0, @1.3, @0.8, @0.9, @0.9, @0.8, @0.8];
    CGFloat total = 7.5;
    UIView *container = [[UIView alloc] init];
    container.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:row];
    UILabel *previous = nil;
    for (NSUInteger i = 0; i < values.count && i < 7; i++) {
        NSString *text = [values[i] isKindOfClass:NSString.class] ? values[i] : @"—";
        UIColor *color = i == 0 ? NCLRColor(1.0, 1.0, 1.0, 1.0)
            : ([text isEqualToString:@"—"] ? NCLRColor(0.48, 0.48, 0.48, 1.0)
                                           : NCLRColor(0.78, 0.78, 0.78, 1.0));
        UILabel *label = [self label:text size:12.5
                               weight:(i == 0 ? UIFontWeightSemibold : UIFontWeightRegular)
                                color:color];
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [label setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                             forAxis:UILayoutConstraintAxisHorizontal];
        [row addSubview:label];
        [label.centerYAnchor constraintEqualToAnchor:row.centerYAnchor].active = YES;
        [label.widthAnchor constraintEqualToAnchor:row.widthAnchor
            multiplier:weights[i].doubleValue / total].active = YES;
        if (previous == nil) {
            [label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor].active = YES;
        } else {
            [label.leadingAnchor constraintEqualToAnchor:previous.trailingAnchor].active = YES;
        }
        previous = label;
    }
    UIView *line = [[UIView alloc] init];
    line.translatesAutoresizingMaskIntoConstraints = NO;
    line.backgroundColor = NCLRColor(0.16, 0.17, 0.20, 1.0);
    [container addSubview:line];
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [row.topAnchor constraintEqualToAnchor:container.topAnchor],
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:36.0],
        [line.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [line.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [line.topAnchor constraintEqualToAnchor:row.bottomAnchor],
        [line.heightAnchor constraintEqualToConstant:(showsDivider ? 0.5 : 0.0)],
        [line.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
    ]];
    return container;
}

- (void)showHomeMessage:(NSString *)message {
    if (message.length == 0) return;
    self.prepareStatusLabel.text = message;
    [self updateLaunchControlsAnimated:YES];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.4 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
        NCLRHomeController *strongSelf = weakSelf;
        if (strongSelf == nil || NCLRResourcePreparer.shared.preparing) return;
        if (![strongSelf.prepareStatusLabel.text isEqualToString:message]) return;
        strongSelf.prepareStatusLabel.text = @"";
        [strongSelf updateLaunchControlsAnimated:YES];
    });
}

- (void)handleServerCardTap:(UITapGestureRecognizer *)sender {
    // 点在「快速启动」按钮上时只启动，不再复制地址。
    if (self.launchButton != nil && self.launchButton.superview != nil) {
        CGPoint point = [sender locationInView:self.launchButton.superview];
        if (CGRectContainsPoint(self.launchButton.frame, point)) return;
    }
    [self copyServerAddress];
}

- (void)copyServerAddress {
    FHMApi *api = FHMApi.shared;
    if ([api serverAddressIsAuto]) {
        [self showHomeMessage:@"启动器会自动选择延迟较低的线路，不需要手动填写地址"];
        return;
    }
    NSString *address = [api configuredServerAddress];
    if (address.length == 0) address = @"mcfhm.cn";
    UIPasteboard.generalPasteboard.string = address;
    [self showHomeMessage:[NSString stringWithFormat:@"已复制服务器地址：%@", address]];
}

- (void)refreshUpdateBanner {
    FHMApi *api = FHMApi.shared;
    BOOL show = [api iosUpdateAvailable] && ![api iosUpdateRequired] && ![api iosSystemUnsupported];
    self.updateBanner.hidden = !show;
    if (!show) return;
    NSString *text = [NSString stringWithFormat:@"新版本 %@ 可用 · 点击更新 ›", api.iosLatestVersion];
    self.updateBannerLabel.text = text;
    self.updateBanner.accessibilityLabel = text;
}

- (void)updateBannerTapped {
    [[UIApplication sharedApplication] openURL:[FHMApi.shared iosUpdateURL]
                                       options:@{}
                             completionHandler:nil];
}

- (void)openAnnouncementLink {
    NSString *value = FHMTrimmed(self.announcementLinkURL ?: @"");
    NSURL *url = value.length > 0 ? [NSURL URLWithString:value] : nil;
    NSString *scheme = url.scheme.lowercaseString;
    if (url == nil || (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"])) {
        [self showHomeMessage:@"公告链接不是有效的网页地址"];
        return;
    }
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
}

- (void)accountDidChange {
    self.joinVerified = NO;
    self.banChecked = NO;
}

- (void)refreshServerInfo {
    __weak typeof(self) weakSelf = self;
    FHMApi *api = FHMApi.shared;
    // 线路探测回来后刷新一次地址显示。
    [api refreshEndpointWithCompletion:^{ [weakSelf applyConfig]; }];
    [api refreshConfig:^(BOOL configOK) {
        NCLRHomeController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        [strongSelf applyConfig];
        // 配置（含 ios 频道）刚拿到，这时候判一次闸门最准。
        // 协议还没同意就先让协议，收起后 viewDidAppear 会再判。
        if (configOK && [NCLRAgreementController hasAcceptedAgreement]) {
            [NCLRUpdateGate presentIfNeededFrom:strongSelf];
        }
        [api refreshStatus:^(BOOL statusOK) {
            [weakSelf applyStatus];
        }];
    }];
}

- (void)applyConfig {
    FHMApi *api = FHMApi.shared;
    NSString *name = [api serverTitle];
    if ([name hasSuffix:@"服务器"] && name.length > 3) {
        name = [name substringToIndex:name.length - 3];
    }
    name = FHMTrimmed(name ?: @"");
    if (name.length == 0) name = @"繁花梦";
    self.serverTitleLabel.text = [NSString stringWithFormat:@"%@ · 生存主服", name];
    self.serverAddressLabel.text = [NSString stringWithFormat:@"%@ · %@",
        [api serverAddressDisplay], [api serverVersionText]];
    [self applyAnnouncement];
    // 配置每 5 分钟刷一次，日志跟着重画，不需要单独再发请求。
    if (self.changelogStack != nil) [self renderChangelogInto:self.changelogStack];
    // 版本闸门与更新提示都吃 config.ios，配置一回来就重新判定。
    // 闸门本身不在这里弹：配置每 20 秒回一次，弹窗会反复糊到脸上；
    // 由 viewDidAppear 和「快速启动」两处拦截。
    [self refreshUpdateBanner];
}

- (void)applyAnnouncement {
    FHMApi *api = FHMApi.shared;
    NSDictionary *configured = [api announcement];
    NSDictionary *info = [api statusAnnouncementInfo];
    if (info != nil) {
        id infoEnabled = info[@"enabled"];
        BOOL enabled = [infoEnabled isKindOfClass:NSNumber.class]
            ? [infoEnabled boolValue] : YES;
        if (!enabled || FHMString(info[@"body"]).length == 0) info = nil;
    }
    if (info == nil) {
        id enabledValue = configured[@"enabled"];
        // Win 版 Bool(ann["enabled"])：缺字段按关闭处理。
        BOOL enabled = [enabledValue isKindOfClass:NSNumber.class]
            ? [enabledValue boolValue] : NO;
        NSString *body = FHMString(configured[@"body"]);
        if (enabled && body.length > 0) info = configured;
    }
    if (info == nil) {
        NSString *legacy = [api statusAnnouncementText];
        if (legacy.length > 0) {
            info = @{@"title" : @"公告", @"body" : legacy, @"level" : @"info"};
        }
    }
    if (info == nil) {
        self.announcementCard.hidden = YES;
        self.announcementLinkButton.hidden = YES;
        self.announcementLinkURL = nil;
        return;
    }
    NSString *level = FHMString(info[@"level"]);
    NSString *title = FHMString(info[@"title"]);
    NSString *body = FHMString(info[@"body"]);
    UIColor *accent = FHMAnnouncementAccent(level);
    self.announcementCard.hidden = NO;
    self.announcementCard.backgroundColor = FHMAnnouncementSurfaceForLevel(level);
    self.announcementTitleLabel.text = title.length > 0 ? title : @"公告";
    self.announcementTitleLabel.textColor = accent;
    self.announcementBodyLabel.text = body ?: @"";
    NSString *linkURL = FHMTrimmed(FHMString(info[@"linkUrl"]) ?: @"");
    self.announcementLinkURL = linkURL.length > 0 ? linkURL : nil;
    if (linkURL.length > 0) {
        NSString *linkText = FHMString(info[@"linkText"]);
        if (linkText.length == 0) linkText = @"查看详情";
        [self.announcementLinkButton setTitle:[linkText stringByAppendingString:@" ›"]
                                     forState:UIControlStateNormal];
        [self.announcementLinkButton setTitleColor:accent forState:UIControlStateNormal];
        self.announcementLinkButton.hidden = NO;
    } else {
        self.announcementLinkButton.hidden = YES;
    }
    // 与 Win 1.3.13 一致：公告条保留，同时按指纹弹一次窗，确认后不再打扰。
    [FHMAnnouncementGate presentIfNeededFrom:self info:info];
}

- (void)setStatValue:(UILabel *)label text:(NSString *)text size:(CGFloat)size color:(UIColor *)color {
    label.text = text;
    label.font = [UIFont systemFontOfSize:size weight:(size >= 30.0 ? UIFontWeightSemibold : UIFontWeightRegular)];
    label.textColor = color;
}

- (void)applyStatus {
    FHMApi *api = FHMApi.shared;
    BOOL online = [api serverOnline];
    NSInteger onlineCount = [api playersOnlineNumber];
    NSInteger maxCount = [api playersMaxNumber];
    UIColor *strong = NCLRColor(1.0, 1.0, 1.0, 1.0);
    UIColor *muted = NCLRColor(0.52, 0.52, 0.52, 1.0);
    UIColor *green = FHMSuccess();
    UIColor *orange = FHMWarning();

    if (online) {
        [self setStatValue:self.onlineValueLabel
                       text:[NSString stringWithFormat:@"%ld", (long)onlineCount]
                       size:30.0 color:strong];
        self.onlineMaxLabel.text = maxCount > 0
            ? [NSString stringWithFormat:@"/ %ld", (long)maxCount] : @"";
    } else {
        [self setStatValue:self.onlineValueLabel text:@"暂无数据" size:13.0 color:muted];
        self.onlineMaxLabel.text = @"";
    }

    NSString *playtime = [api playtimeText];
    if (playtime.length > 0) {
        [self setStatValue:self.playtimeValueLabel text:playtime size:30.0 color:strong];
    } else {
        [self setStatValue:self.playtimeValueLabel text:@"暂无数据" size:13.0 color:muted];
    }

    NSInteger latency = [api latencyMilliseconds];
    if (online && latency >= 0 && latency <= 2000) {
        [self setStatValue:self.latencyValueLabel
                       text:[NSString stringWithFormat:@"%ld", (long)latency]
                       size:30.0 color:(latency <= 800 ? green : orange)];
        self.latencyUnitLabel.text = @"ms";
    } else {
        [self setStatValue:self.latencyValueLabel text:@"暂无数据" size:13.0 color:muted];
        self.latencyUnitLabel.text = @"";
    }

    self.serverStateLabel.text = online ? @"在线" : @"离线";
    self.serverStateLabel.textColor = online ? green : orange;
    self.serverStatusDot.backgroundColor = online ? FHMStatusDot() : orange;

    [self applyWorlds];
    [self applyAnnouncement];
}

- (void)applyWorlds {
    for (UIView *view in self.worldStack.arrangedSubviews.copy) {
        [self.worldStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    NSMutableArray *worlds = [[FHMApi.shared worlds] mutableCopy];
    if (worlds.count == 0) {
        worlds = [@[
            @{@"name" : @"world", @"environment" : @"主世界"},
            @{@"name" : @"world_nether", @"environment" : @"下界"},
            @{@"name" : @"world_the_end", @"environment" : @"末地"},
        ] mutableCopy];
    }
    for (NSInteger index = 0; index < (NSInteger)worlds.count; index++) {
        id item = worlds[index];
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *world = item;
        NSString *name = FHMString(world[@"name"]);
        if (name.length == 0) name = FHMString(world[@"world"]);
        if (name.length == 0) continue;

        NSString *environment = FHMString(world[@"environment"]);
        if (environment.length == 0) {
            NSString *key = FHMString(world[@"environmentKey"]).lowercaseString;
            if ([key isEqualToString:@"normal"] || [key isEqualToString:@"overworld"]) environment = @"主世界";
            else if ([key isEqualToString:@"nether"]) environment = @"下界";
            else if ([key isEqualToString:@"the_end"] || [key isEqualToString:@"end"]) environment = @"末地";
        }
        if (environment.length == 0) environment = @"—";

        id playersValue = world[@"players"];
        NSString *players = [playersValue isKindOfClass:NSNumber.class]
            ? [NSString stringWithFormat:@"%ld", (long)[playersValue integerValue]] : @"—";
        id dayValue = world[@"day"];
        NSString *day = [dayValue isKindOfClass:NSNumber.class]
            ? [NSString stringWithFormat:@"%ld", (long)[dayValue integerValue]] : @"—";
        NSString *time = FHMClockText(world[@"time"]);
        if (time.length == 0) time = @"—";
        NSString *weather = FHMString(world[@"weather"]);
        if (weather.length == 0) weather = @"—";
        NSString *difficulty = FHMString(world[@"difficulty"]);
        if (difficulty.length == 0) difficulty = @"—";

        [self.worldStack addArrangedSubview:[self worldRowWithValues:
            @[name, environment, players, day, time, weather, difficulty]
            showsDivider:(index < (NSInteger)worlds.count - 1)]];
    }
}

- (void)presentJoinRejection:(NSString *)message ban:(NSDictionary *)ban {
    if (ban == nil) {
        [self showLaunchError:message];
        return;
    }
    NSString *reason = NCLRString(ban[@"reason"]);
    NSString *expires = NCLRString(ban[@"expires"]);
    NSString *created = NCLRString(ban[@"created"]);
    NSString *playerName = NCLRString(ban[@"name"]);
    BOOL permanent = [ban[@"permanent"] isKindOfClass:NSNumber.class]
        ? [ban[@"permanent"] boolValue] : (expires.length == 0);
    NSDictionary *notice = [FHMApi.shared banNotice];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSString *intro = NCLRString(notice[@"intro"]);
    if (intro.length > 0) [lines addObject:intro];
    if (playerName.length > 0) [lines addObject:[NSString stringWithFormat:@"玩家：%@", playerName]];
    if (reason.length > 0) [lines addObject:[NSString stringWithFormat:@"原因：%@", reason]];
    if (created.length > 0) [lines addObject:[NSString stringWithFormat:@"封禁时间：%@", created]];
    [lines addObject:[NSString stringWithFormat:@"期限：%@",
        permanent ? @"永久" : (expires.length > 0 ? expires : @"未知")]];
    NSString *title = NCLRString(notice[@"title"]);
    if (title.length == 0) title = @"你已被繁花梦服务器封禁";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:[lines componentsJoinedByString:@"\n"]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    NSString *appeal = NCLRString(notice[@"appealUrl"]);
    if (appeal.length == 0) appeal = @"https://ss.mcfhm.cn";
    NSURL *appealURL = [NSURL URLWithString:appeal];
    NSString *appealScheme = appealURL.scheme.lowercaseString;
    if (appealURL != nil &&
        ([appealScheme isEqualToString:@"http"] || [appealScheme isEqualToString:@"https"])) {
        NSString *appealText = NCLRString(notice[@"appealText"]);
        if (appealText.length == 0) appealText = @"前往申诉";
        [alert addAction:[UIAlertAction actionWithTitle:appealText
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [[UIApplication sharedApplication] openURL:appealURL
                                                 options:@{}
                                       completionHandler:nil];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)updateLaunchControlsAnimated:(BOOL)animated {
    NCLRResourcePreparer *preparer = NCLRResourcePreparer.shared;
    BOOL preparing = preparer.preparing;
    NSString *title = self.checkingAccount ? @"正在验证账号…" : @"快速启动";
    if (preparing) {
        title = preparer.cancelRequested ? @"正在取消…"
            : preparer.cancellable ? @"正在下载游戏资源…" : @"正在组装游戏资源…";
    }
    [self.launchButton setTitle:title forState:UIControlStateNormal];
    self.launchButton.enabled = !preparing && !self.checkingAccount;
    BOOL showProgress = preparing && !preparer.cancelRequested;
    BOOL showCancel = showProgress && preparer.cancellable;
    BOOL changed = (self.launchProgress.hidden == showProgress ||
                    self.cancelLaunchDownload.hidden == showCancel ||
                    self.prepareStatusLabel.hidden == (self.prepareStatusLabel.text.length > 0));
    void (^layout)(void) = ^{
        self.launchProgress.hidden = !showProgress;
        self.cancelLaunchDownload.hidden = !showCancel;
        self.prepareStatusLabel.hidden = self.prepareStatusLabel.text.length == 0;
        [self.view layoutIfNeeded];
    };
    if (changed && animated && !UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.20 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:layout completion:nil];
    } else if (changed) {
        layout();
    }
    [self.launchProgress setProgress:preparer.progressValue
                           animated:animated && !UIAccessibilityIsReduceMotionEnabled()];
}

- (void)cancelLaunchPreparation {
    [NCLRResourcePreparer.shared cancel];
    self.prepareStatusLabel.text = @"正在取消，已下载的资源会保留";
    [self updateLaunchControlsAnimated:YES];
}

- (void)showLaunchError:(NSString *)message {
    self.prepareStatusLabel.text = message;
    [self updateLaunchControlsAnimated:YES];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法启动游戏" message:message
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)writePerformanceOptions {
    NSString *path = [NCLRDocuments() stringByAppendingPathComponent:@"options.txt"];
    NSMutableArray<NSString *> *lines = [[[NSString stringWithContentsOfFile:path
                                                                  encoding:NSUTF8StringEncoding
                                                                     error:nil]
        componentsSeparatedByString:@"\n"] mutableCopy] ?: [NSMutableArray array];
    NSDictionary<NSString *, NSString *> *wanted = @{
        @"maxFps" : @"120",
        @"batteryMode" : @"false",
        @"enableVsync" : @"true",
    };
    for (NSString *key in wanted) {
        NSString *prefix = [key stringByAppendingString:@":"];
        NSInteger found = -1;
        for (NSInteger i = 0; i < (NSInteger)lines.count; i++) {
            if ([lines[i] hasPrefix:prefix]) {
                found = i;
                break;
            }
        }
        NSString *line = [prefix stringByAppendingString:wanted[key]];
        if (found >= 0) {
            lines[found] = line;
        } else {
            [lines addObject:line];
        }
    }
    [[lines componentsJoinedByString:@"\n"] writeToFile:path atomically:YES
                                                encoding:NSUTF8StringEncoding error:nil];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [NCLRAgreementController presentIfNeededFrom:self];
    // 协议之后再看版本：首页出现时把关一次，启动按钮里还会再拦一次。
    // 协议没同意时先不弹，等协议收起、首页再次 viewDidAppear 时再看。
    if ([NCLRAgreementController hasAcceptedAgreement]) {
        [NCLRUpdateGate presentIfNeededFrom:self];
        [self applyAnnouncement];
    }
}

- (void)launchTapped {
    if (NCLRResourcePreparer.shared.preparing || self.checkingAccount) return;
    // 配置还没回来时先拉一次，免得闸门基于空配置放行。
    if (FHMApi.shared.config == nil) {
        [FHMApi.shared refreshConfig:^(BOOL ok) { (void)ok; }];
    }
    if (![NCLRAgreementController hasAcceptedAgreement]) {
        [NCLRAgreementController presentIfNeededFrom:self];
        return;
    }
    if ([NCLRUpdateGate presentIfNeededFrom:self]) return;
    NCLRAuth *auth = NCLRAuth.shared;
    if (auth.token.length == 0 || NCLRTokenExpired(auth.token)) {
        // 与 Win 版一致：优先用 refresh_token 续期，续不上才要求重新登录。
        if (auth.refreshToken.length == 0) {
            BOOL expired = auth.token.length > 0;
            if (expired) {
                [auth logout];
                [[NSNotificationCenter defaultCenter] postNotificationName:NCLRAvatarUpdatedNotification object:auth];
            }
            [self showLaunchError:expired ? @"正版登录状态已失效，请到个人主页重新登录。"
                                          : @"请先在个人主页登录 Microsoft 正版账号，再启动游戏。"];
            return;
        }
        __weak typeof(self) weakSelf = self;
        self.checkingAccount = YES;
        self.prepareStatusLabel.text = @"正在续期正版登录…";
        [self updateLaunchControlsAnimated:YES];
        [auth ensureValidTokenWithCompletion:^(NSString *token, NSString *error) {
            NCLRHomeController *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            strongSelf.checkingAccount = NO;
            if (error.length > 0 || token.length == 0) {
                [strongSelf updateLaunchControlsAnimated:YES];
                [strongSelf showLaunchError:(error.length > 0 ? error
                    : @"正版登录状态已失效，请到个人主页重新登录。")];
                return;
            }
            [strongSelf updateLaunchControlsAnimated:NO];
            [strongSelf launchTapped];
        }];
        return;
    }
    if (auth.uuid.length == 0 || !NCLRAvatarURLForName(auth.name)) {
        self.checkingAccount = YES;
        [self updateLaunchControlsAnimated:YES];
        [auth fetchProfileWithToken:auth.token completion:^(NSString *token, NSString *name, NSString *error) {
            self.checkingAccount = NO;
            if (!self.viewIfLoaded.window) return;
            if (error) {
                [self showLaunchError:@"无法确认玩家资料。请检查网络，或退出账号后重新登录。"];
                return;
            }
            [self launchTapped];
        }];
        return;
    }

    // 和 Win 版一致：先查封禁名单，命中就终止，不下载资源、不申请票据。
    if (!self.banChecked) {
        __weak typeof(self) weakSelf = self;
        self.checkingAccount = YES;
        self.prepareStatusLabel.text = @"正在检查封禁名单…";
        [self updateLaunchControlsAnimated:YES];
        [FHMApi.shared checkBanWithName:auth.name uuid:auth.uuid completion:^(BOOL banned, NSDictionary *ban) {
            NCLRHomeController *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            strongSelf.checkingAccount = NO;
            strongSelf.banChecked = YES;
            if (banned) {
                strongSelf.banChecked = NO;
                [strongSelf updateLaunchControlsAnimated:YES];
                [strongSelf presentJoinRejection:@"你已被繁花梦服务器封禁" ban:ban];
                return;
            }
            [strongSelf launchTapped];
        }];
        return;
    }

    NSString *resources = [NCLRDocuments() stringByAppendingPathComponent:@"horizon-client/26.3"];
    NSFileManager *files = NSFileManager.defaultManager;
    NSArray<NSString *> *required = @[@"horizon-resources.json", @"assets/minecraft/sounds.json", @"assets/minecraft/sounds"];
    for (NSString *relative in required) {
        if (![files fileExistsAtPath:[resources stringByAppendingPathComponent:relative]]) {
            [self prepareResources];
            return;
        }
    }

    // 正版账号进服前先换票并提交握手，失败就不进游戏。
    if (!self.joinVerified) {
        __weak typeof(self) weakSelf = self;
        self.checkingAccount = YES;
        self.prepareStatusLabel.text = @"正在校验进服资格…";
        [self updateLaunchControlsAnimated:YES];
        [FHMApi.shared verifyJoinWithToken:auth.token completion:^(NSString *error, NSDictionary *handshakeBan) {
            NCLRHomeController *innerSelf = weakSelf;
            if (innerSelf == nil) return;
            innerSelf.checkingAccount = NO;
            if (error.length > 0) {
                [innerSelf updateLaunchControlsAnimated:YES];
                [innerSelf presentJoinRejection:error ban:handshakeBan];
                return;
            }
            innerSelf.joinVerified = YES;
            [innerSelf launchTapped];
        }];
        return;
    }

    [self writePerformanceOptions];
    [NCLRKeymap.shared save];
    NSString *game = NCLRDocuments();
    NCLRCreateDirectory(game);
    NSString *sessionPath = [game stringByAppendingPathComponent:@".nclr-session.json"];
    setenv("HORIZON_HOME", game.UTF8String, 1);
    unsetenv("HORIZON_OFFLINE_SKIN");
    unsetenv("HORIZON_OFFLINE_CAPE");
    unsetenv("HORIZON_OFFLINE_SKIN_MODEL");
    NSData *sessionData = [NSJSONSerialization dataWithJSONObject:@{
        @"name": auth.name, @"uuid": auth.uuid, @"access_token": auth.token, @"user_type": @"msa"
    } options:0 error:nil];
    if (![sessionData writeToFile:sessionPath options:NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication error:nil] ||
        ![files setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:sessionPath error:nil]) {
        [files removeItemAtPath:sessionPath error:nil];
        [self showLaunchError:@"无法建立正版游戏会话，请检查设备可用空间。"];
        return;
    }
    setenv("HORIZON_SESSION_FILE", sessionPath.UTF8String, 1);
    unsetenv("HORIZON_PLAYER_NAME");
    NSDictionary *appearance = NCLRReadAppearance(auth.uuid);
    NSString *skinPath = NCLRTextureCache(auth.uuid, @"skin.png");
    NSString *capePath = NCLRTextureCache(auth.uuid, @"cape.png");
    NSDictionary *skin = NCLRActiveTexture(appearance, @"skins");
    if (skin && skinPath && [files fileExistsAtPath:skinPath]) {
        setenv("HORIZON_OFFLINE_SKIN", skinPath.UTF8String, 1);
        BOOL slim = [NCLRString(skin[@"variant"]).lowercaseString isEqualToString:@"slim"];
        setenv("HORIZON_OFFLINE_SKIN_MODEL", slim ? "slim" : "classic", 1);
    }
    if (NCLRActiveTexture(appearance, @"capes") && capePath && [files fileExistsAtPath:capePath]) {
        setenv("HORIZON_OFFLINE_CAPE", capePath.UTF8String, 1);
    }
    NSInteger screenLimit = self.view.window.screen.maximumFramesPerSecond;
    BOOL highRefresh = screenLimit >= 120 && !NSProcessInfo.processInfo.isLowPowerModeEnabled;
    setenv("HORIZON_IOS_FPS", highRefresh ? "120" : "60", 1);
    unsetenv("HORIZON_NO_AUDIO");
    AVAudioSession *audio = AVAudioSession.sharedInstance;
    [audio setCategory:AVAudioSessionCategoryPlayback error:nil];
    [audio setActive:YES error:nil];
    setenv("HORIZON_NO_DISCORD", "1", 1);
    // This call starts winit only now. The patched winit attaches to the
    // already-running UIApplication and drives its loop without a second
    // UIApplicationMain.
    UIWindow *launcherWindow = self.view.window;
    launcherWindow.userInteractionEnabled = NO;
    [launcherWindow resignKeyWindow];
    launcherWindow.hidden = YES;
    NCLRDisplayCadence *cadence = [NCLRDisplayCadence new];
    CADisplayLink *display = [CADisplayLink displayLinkWithTarget:cadence selector:@selector(displayTick:)];
    display.preferredFrameRateRange = highRefresh ? CAFrameRateRangeMake(80, 120, 120)
                                                 : CAFrameRateRangeMake(30, 60, 60);
    [display addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    NCLRKeymap *keymap = NCLRKeymap.shared;
    if (keymap.gyroSource == 1) {
        [NCLRGyro.shared startWithScene:launcherWindow.windowScene
                            sensitivity:keymap.gyroSensitivity
                                invertX:keymap.gyroInvertX
                                invertY:keymap.gyroInvertY];
    }
    NCLRGyroDeadzone = keymap.gyroDeadzone;
    // The engine reports load failures on stderr; on a phone that goes to the
    // system log, which the person cannot read. Keep a copy beside the game
    // files so a failing world can be diagnosed from the device.
    NSString *engineLog = [NCLRDocuments() stringByAppendingPathComponent:@"engine.log"];
    int logHandle = open(engineLog.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (logHandle >= 0) {
        dup2(logHandle, STDOUT_FILENO);
        dup2(logHandle, STDERR_FILENO);
        close(logHandle);
        fprintf(stderr, "NCLR engine start %s\n", NSDate.date.description.UTF8String);
        fflush(stderr);
    }
    [[NCLRHardwareInput shared] start];
    [NCLRGamepad.shared start];
    horizon_ios_set_haptic_hook(&NCLRHapticBridge);
    // The engine picks HDR10 whenever the surface's colorspaces list it, and an
    // SDR panel can still list it; on those screens the HDR10 frame presented
    // black. "off" matches no HDR output name, so the renderer stays SDR.
    BOOL displayHDR = NCLRDisplayOffersHDR();
    if (displayHDR) {
        unsetenv("HORIZON_HDR_OUTPUT");
    } else {
        setenv("HORIZON_HDR_OUTPUT", "off", 1);
    }
    NCLRLog(@"engine start: resources=%@ display_hdr=%d refresh=%ld",
            resources.lastPathComponent, displayHDR, (long)screenLimit);
    NSString *joinAddress = [FHMApi.shared joinAddress];
    if (joinAddress.length > 0) {
        setenv("HORIZON_QUICK_PLAY", joinAddress.UTF8String, 1);
    } else {
        unsetenv("HORIZON_QUICK_PLAY");
    }
    int result = horizon_ios_run(resources.UTF8String, game.UTF8String);
    unsetenv("HORIZON_QUICK_PLAY");
    // 票据只有 180 秒有效期，每次进游戏都重新换票。
    self.joinVerified = NO;
    self.banChecked = NO;
    NCLRLog(@"engine returned %d", result);
    horizon_ios_set_haptic_hook(NULL);
    [NCLRGamepad.shared stop];
    [[NCLRHardwareInput shared] stop];
    [NCLRGyro.shared stop];
    [display invalidate];
    unsetenv("HORIZON_SESSION_FILE");
    [files removeItemAtPath:sessionPath error:nil];
    [audio setActive:NO error:nil];
    launcherWindow.userInteractionEnabled = YES;
    [launcherWindow makeKeyAndVisible];
    if (result != 0) [self showLaunchError:@"引擎未接受启动请求，请重新登录或重新启动应用。"];
}

- (void)prepareProgress:(NSNotification *)note {
    self.prepareStatusLabel.text = note.userInfo[@"line"];
    [self updateLaunchControlsAnimated:YES];
}

- (void)prepareFinished:(NSNotification *)note {
    self.prepareStatusLabel.text = note.userInfo[@"status"];
    [self updateLaunchControlsAnimated:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.endpointTimer invalidate];
    self.endpointTimer = nil;
}

- (void)dealloc {
    [self.endpointTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)prepareResources {
    if (NCLRResourcePreparer.shared.preparing) return;
    self.prepareStatusLabel.text = @"正在检查游戏资源…";
    [[NCLRResourcePreparer shared] prepareWithProgress:nil completion:^(NSString *error) {
        if (!self.viewIfLoaded.window || [error isEqualToString:@"下载已取消"]) return;
        if (error.length > 0) {
            UIAlertController *fail = [UIAlertController alertControllerWithTitle:@"资源准备失败"
                                                                           message:error
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [fail addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:fail animated:YES completion:nil];
        } else {
            [self launchTapped];
        }
    }];
    [self updateLaunchControlsAnimated:YES];
}
@end

@interface NCLRVersionsController : NCLRPageController
@property (nonatomic, strong) UIView *prepareCard;
@property (nonatomic, strong) UIProgressView *prepareBar;
@property (nonatomic, strong) UILabel *prepareLabel;
@property (nonatomic, strong) UIButton *cancelPrepare;
@end

@implementation NCLRVersionsController
- (void)viewDidLoad {
    [super viewDidLoad];
    [self setupPage];
    [self.stack addArrangedSubview:[self headerWithTitle:@"版本"
                                                subtitle:@"繁花梦固定使用 Minecraft 26.3，只下载这一套资源"
                                             actionTitle:nil action:nil]];
    NCLRStore *store = NCLRStore.shared;
    for (NCLRVersion *version in store.versions) {
        UIView *card = [self card];
        UIView *row = [self rowWithTitle:version.name
                                 detail:[NSString stringWithFormat:@"%@ · %@ · %@",
                                    version.gameVersion, version.loader,
                                    version.installed ? @"已安装" : @"仅配置"]];
        BOOL current = [version.identifier isEqualToString:store.selectedVersion];
        NSString *selectTitle = current ? @"当前" : @"选择";
        UIButton *select = [self button:selectTitle
                                     action:@selector(selectTapped:) primary:NO];
        select.enabled = !current;
        select.tag = [store.versions indexOfObject:version];
        [card addSubview:row];
        [card addSubview:select];
        [NSLayoutConstraint activateConstraints:@[
            [row.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [row.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],
            [row.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
            [row.trailingAnchor constraintLessThanOrEqualToAnchor:select.leadingAnchor constant:-12.0],
            [select.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],
            [select.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
            [select.widthAnchor constraintEqualToConstant:80.0],
        ]];
        [self.stack addArrangedSubview:card];
    }
    UIView *prepare = [self card];
    prepare.hidden = YES;
    UILabel *prepareLabel = [self label:@"准备游戏资源"
                                  size:11.0 weight:UIFontWeightSemibold
                                 color:NCLRColor(0.92, 0.92, 0.92, 1.0)];
    UIButton *cancelPrepare = [self button:@"取消" action:@selector(cancelPrepareTapped) primary:NO];
    cancelPrepare.titleLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
    [prepare addSubview:cancelPrepare];
    UIProgressView *prepareBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    prepareBar.translatesAutoresizingMaskIntoConstraints = NO;
    prepareBar.progressTintColor = FHMSuccess();
    prepareBar.trackTintColor = NCLRColor(0.95, 0.95, 0.95, 0.17);
    [prepare addSubview:prepareLabel];
    [prepare addSubview:prepareBar];
    [NSLayoutConstraint activateConstraints:@[
        [prepareLabel.leadingAnchor constraintEqualToAnchor:prepare.leadingAnchor constant:16.0],
        [prepareLabel.trailingAnchor constraintLessThanOrEqualToAnchor:cancelPrepare.leadingAnchor constant:-8.0],
        [cancelPrepare.trailingAnchor constraintEqualToAnchor:prepare.trailingAnchor constant:-14.0],
        [cancelPrepare.centerYAnchor constraintEqualToAnchor:prepare.centerYAnchor],
        [cancelPrepare.widthAnchor constraintEqualToConstant:56.0],
        [cancelPrepare.heightAnchor constraintGreaterThanOrEqualToConstant:44.0],
        [prepare.heightAnchor constraintGreaterThanOrEqualToConstant:56.0],
        [prepareLabel.topAnchor constraintEqualToAnchor:prepare.topAnchor constant:13.0],
        [prepareBar.leadingAnchor constraintEqualToAnchor:prepare.leadingAnchor constant:16.0],
        [prepareBar.trailingAnchor constraintEqualToAnchor:cancelPrepare.leadingAnchor constant:-8.0],
        [prepareBar.topAnchor constraintEqualToAnchor:prepareLabel.bottomAnchor constant:9.0],
        [prepareBar.bottomAnchor constraintEqualToAnchor:prepare.bottomAnchor constant:-14.0],
    ]];
    self.prepareCard = prepare;
    self.prepareLabel = prepareLabel;
    self.cancelPrepare = cancelPrepare;
    self.prepareBar = prepareBar;
    [self.stack addArrangedSubview:prepare];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(prepareProgress:)
                                                 name:NCLRPrepareProgressNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(prepareFinished:)
                                                 name:NCLRPrepareFinishedNotification
                                               object:nil];
    if (NCLRResourcePreparer.shared.preparing) {
        prepare.hidden = NO;
        prepareLabel.text = NCLRResourcePreparer.shared.lastLine ?: @"准备游戏资源";
        prepareBar.progress = NCLRResourcePreparer.shared.progressValue;
        cancelPrepare.enabled = NCLRResourcePreparer.shared.cancellable && !NCLRResourcePreparer.shared.cancelRequested;
        prepare.hidden = NCLRResourcePreparer.shared.cancelRequested;
    }

    UILabel *note = [self label:@"繁花梦固定使用 Minecraft 26.3。点“快速启动”时会自动校验并补齐资源，启动器不绑定引擎生命周期。"
                            size:10.0 weight:UIFontWeightRegular
                           color:NCLRColor(0.50, 0.50, 0.50, 1.0)];
    [self.stack addArrangedSubview:note];
}

- (void)prepareProgress:(NSNotification *)note {
    self.prepareCard.hidden = NO;
    self.prepareLabel.text = note.userInfo[@"line"] ?: @"准备游戏资源";
    self.prepareBar.progress = NCLRResourcePreparer.shared.progressValue;
    self.cancelPrepare.enabled = NCLRResourcePreparer.shared.cancellable;
}

- (void)prepareFinished:(NSNotification *)note {
    self.prepareCard.hidden = YES;
    self.cancelPrepare.enabled = YES;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)cancelPrepareTapped {
    [[NCLRResourcePreparer shared] cancel];
    self.prepareCard.hidden = YES;
    self.cancelPrepare.enabled = NO;
}

- (void)selectTapped:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)NCLRStore.shared.versions.count) {
        return;
    }
    [NCLRStore.shared selectVersion:NCLRStore.shared.versions[sender.tag]];
    if (self.onDataChanged) self.onDataChanged();
}
@end

@interface NCLRAccountController : NCLRPageController <UIDocumentPickerDelegate>
@property (nonatomic, strong) UILabel *statsTotalLabel;
@property (nonatomic, strong) UILabel *statsWeekLabel;
@property (nonatomic, strong) UILabel *statsTodayLabel;
@property (nonatomic, strong) UILabel *statsFirstLabel;
@property (nonatomic, strong) UIView *statsDot;
@property (nonatomic, copy) NSString *statsUser;
@property (nonatomic, assign) NSTimeInterval statsLoadedAt;
@property (nonatomic, assign) NSInteger statsGeneration;
@property (nonatomic, strong) NSTimer *statsTimer;
@property (nonatomic, strong) UILabel *capeValueLabel;
@property (nonatomic, weak) UIView *capeCard;
@end

@implementation NCLRAccountController
- (void)viewDidLoad {
    [super viewDidLoad];
    [self setupPage];
    [self.stack addArrangedSubview:[self headerWithTitle:@"个人主页" subtitle:@"Microsoft / Minecraft 正版账号"
                                             actionTitle:nil action:nil]];
    NCLRAuth *auth = NCLRAuth.shared;
    BOOL premium = auth.token.length > 0;
    UIView *account = [self card];
    NSString *avatarText = premium ? [(auth.name ?: @"正") substringToIndex:1] : @"N";
    UILabel *avatar = [self label:avatarText
                             size:24.0 weight:UIFontWeightBold
                            color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    avatar.textAlignment = NSTextAlignmentCenter;
    avatar.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    avatar.layer.cornerRadius = 0.0;
    avatar.layer.masksToBounds = NO;
    avatar.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageView *avatarImage = [[UIImageView alloc] init];
    avatarImage.translatesAutoresizingMaskIntoConstraints = NO;
    avatarImage.contentMode = UIViewContentModeScaleAspectFit;
    avatarImage.layer.cornerRadius = 0.0;
    avatarImage.layer.masksToBounds = NO;
    avatarImage.hidden = NO;
    [account addSubview:avatarImage];
    NCLRLoadRemoteAvatar(auth.avatarURL, avatarImage, avatar);
    NSString *nameText = premium ? (auth.name ?: @"正版用户") : @"未登录";
    UILabel *name = [self label:nameText
                            size:20.0 weight:UIFontWeightSemibold
                           color:NCLRColor(1.0, 1.0, 1.0, 1.0)];
    NSString *detailText = auth.token.length > 0
        ? @"Microsoft 正版"
        : @"未登录。登录后才能准备资源并启动游戏。";
    UILabel *detail = [self label:detailText
                             size:11.0 weight:UIFontWeightRegular
                            color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
    NSString *loginText = auth.token.length > 0 ? @"退出登录" : @"登录正式账号";
    UIButton *login = [self button:loginText
                            action:@selector(loginTapped) primary:auth.token.length == 0];
    [account addSubview:avatar];
    [account addSubview:avatarImage];
    [account addSubview:name];
    [account addSubview:detail];
    [account addSubview:login];
    [NSLayoutConstraint activateConstraints:@[
        [avatar.leadingAnchor constraintEqualToAnchor:account.leadingAnchor constant:16.0],
        [avatar.topAnchor constraintEqualToAnchor:account.topAnchor constant:16.0],
        [avatar.widthAnchor constraintEqualToConstant:46.0],
        [avatar.heightAnchor constraintEqualToConstant:46.0],
        [avatarImage.leadingAnchor constraintEqualToAnchor:avatar.leadingAnchor],
        [avatarImage.topAnchor constraintEqualToAnchor:avatar.topAnchor],
        [avatarImage.widthAnchor constraintEqualToAnchor:avatar.widthAnchor],
        [avatarImage.heightAnchor constraintEqualToAnchor:avatar.heightAnchor],
        [name.leadingAnchor constraintEqualToAnchor:avatar.trailingAnchor constant:12.0],
        [name.topAnchor constraintEqualToAnchor:avatar.topAnchor constant:1.0],
        [name.trailingAnchor constraintEqualToAnchor:account.trailingAnchor constant:-16.0],
        [detail.leadingAnchor constraintEqualToAnchor:name.leadingAnchor],
        [detail.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:4.0],
        [detail.trailingAnchor constraintEqualToAnchor:account.trailingAnchor constant:-16.0],
        [login.leadingAnchor constraintEqualToAnchor:account.leadingAnchor constant:16.0],
        [login.trailingAnchor constraintEqualToAnchor:account.trailingAnchor constant:-16.0],
        [login.topAnchor constraintEqualToAnchor:avatar.bottomAnchor constant:14.0],
        [login.bottomAnchor constraintEqualToAnchor:account.bottomAnchor constant:-16.0],
    ]];
    [self.stack addArrangedSubview:account];
    [self.stack addArrangedSubview:[self playtimeCard]];
    [self.stack addArrangedSubview:[self skinCard]];
    [self.stack addArrangedSubview:[self capePanelView]];
    [self refreshCapeLabel];
}

- (UIView *)playtimeCard {
    UIView *card = [self card];
    UILabel *title = [self eyebrow:@"游玩时间"];
    UIView *dot = [[UIView alloc] init];
    dot.translatesAutoresizingMaskIntoConstraints = NO;
    dot.backgroundColor = FHMWarning();
    dot.layer.cornerRadius = 3.0;
    [dot.widthAnchor constraintEqualToConstant:6.0].active = YES;
    [dot.heightAnchor constraintEqualToConstant:6.0].active = YES;
    UIStackView *titleRow = [[UIStackView alloc] initWithArrangedSubviews:@[title, dot]];
    titleRow.axis = UILayoutConstraintAxisHorizontal;
    titleRow.spacing = 8.0;
    titleRow.alignment = UIStackViewAlignmentCenter;

    UILabel *totalCaption = [self label:@"总计在线时间" size:11.0 weight:UIFontWeightRegular
                                    color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
    UILabel *total = [self label:@"—" size:30.0 weight:UIFontWeightSemibold
                             color:NCLRColor(1.0, 1.0, 1.0, 1.0)];
    total.adjustsFontSizeToFitWidth = YES;
    total.minimumScaleFactor = 0.7;
    total.numberOfLines = 1;
    UILabel *week = [self label:@"暂无" size:12.0 weight:UIFontWeightRegular
                            color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
    UILabel *today = [self label:@"暂无" size:12.0 weight:UIFontWeightRegular
                             color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
    UILabel *firstJoin = [self label:@"暂无" size:12.0 weight:UIFontWeightRegular
                                 color:NCLRColor(0.58, 0.58, 0.58, 1.0)];

    UIStackView *columns = [[UIStackView alloc] init];
    columns.axis = UILayoutConstraintAxisHorizontal;
    columns.distribution = UIStackViewDistributionFillEqually;
    columns.spacing = 12.0;
    for (NSString *captionText in @[@"本周", @"今日", @"首次上线"]) {
        UILabel *caption = [self label:captionText size:11.0 weight:UIFontWeightRegular
                                    color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
        NSInteger index = [@[@"本周", @"今日", @"首次上线"] indexOfObject:captionText];
        UILabel *value = index == 0 ? week : (index == 1 ? today : firstJoin);
        UIStackView *column = [[UIStackView alloc] initWithArrangedSubviews:@[caption, value]];
        column.axis = UILayoutConstraintAxisVertical;
        column.spacing = 6.0;
        [columns addArrangedSubview:column];
    }

    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:
        @[titleRow, totalCaption, total, columns]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 10.0;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
    ]];

    self.statsDot = dot;
    self.statsTotalLabel = total;
    self.statsWeekLabel = week;
    self.statsTodayLabel = today;
    self.statsFirstLabel = firstJoin;
    [self refreshStatsForce:YES];
    return card;
}

/// Win 版 ProfileView.Bind：登录后按 60 秒节流刷新，切换账号立刻重取。
- (void)refreshStatsForce:(BOOL)force {
    UILabel *total = self.statsTotalLabel;
    if (total == nil) return;
    NCLRAuth *auth = NCLRAuth.shared;
    NSString *name = auth.token.length > 0 ? (auth.name ?: @"") : @"";
    if (name.length == 0) {
        self.statsUser = @"";
        self.statsLoadedAt = 0;
        self.statsGeneration += 1;
        total.attributedText = FHMPlaytimeStatusText(@"未登录");
        self.statsWeekLabel.text = @"—";
        self.statsTodayLabel.text = @"—";
        self.statsFirstLabel.text = @"—";
        self.statsDot.backgroundColor = FHMWarning();
        return;
    }
    BOOL userChanged = ![name isEqualToString:(self.statsUser ?: @"")];
    if (userChanged) {
        self.statsUser = name;
        self.statsLoadedAt = 0;
        self.statsGeneration += 1;
        total.attributedText = FHMLoadingPlaytime();
    }
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (!force && self.statsLoadedAt > 0 && now - self.statsLoadedAt < 60.0) return;
    self.statsLoadedAt = now;
    self.statsGeneration += 1;
    NSInteger generation = self.statsGeneration;
    __weak typeof(self) weakSelf = self;
    [FHMApi.shared refreshPlayerStatsWithName:name completion:^(NSDictionary *stats) {
        NCLRAccountController *strongSelf = weakSelf;
        if (strongSelf == nil || generation != strongSelf.statsGeneration) return;
        UILabel *totalLabel = strongSelf.statsTotalLabel;
        if (stats == nil) {
            strongSelf.statsDot.backgroundColor = FHMWarning();
            totalLabel.attributedText = FHMPlaytimeStatusText(@"暂无数据");
            strongSelf.statsWeekLabel.text = @"暂无";
            strongSelf.statsTodayLabel.text = @"暂无";
            strongSelf.statsFirstLabel.text = @"暂无";
            return;
        }
        strongSelf.statsDot.backgroundColor = FHMSuccess();
        long long seconds = 0;
        id value = stats[@"playtimeSeconds"];
        if ([value isKindOfClass:NSNumber.class]) seconds = [value longLongValue];
        BOOL found = [stats[@"found"] isKindOfClass:NSNumber.class]
            ? [stats[@"found"] boolValue] : YES;
        if (found) {
            totalLabel.attributedText = FHMAttributedPlaytime(seconds);
        } else {
            totalLabel.attributedText = FHMPlaytimeStatusText(@"暂无数据");
            strongSelf.statsDot.backgroundColor = FHMWarning();
        }
        long long weekSeconds = [stats[@"weekSeconds"] isKindOfClass:NSNumber.class] ? [stats[@"weekSeconds"] longLongValue] : 0;
        long long todaySeconds = [stats[@"todaySeconds"] isKindOfClass:NSNumber.class] ? [stats[@"todaySeconds"] longLongValue] : 0;
        strongSelf.statsWeekLabel.text = found ? FHMProfileDuration(weekSeconds) : @"暂无";
        strongSelf.statsTodayLabel.text = found ? FHMProfileDuration(todaySeconds) : @"暂无";
        NSString *first = FHMString(stats[@"firstPlayed"]);
        strongSelf.statsFirstLabel.text = first.length >= 10 ? [first substringToIndex:10] : @"暂无";
    }];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshStatsForce:NO];
    [self.statsTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.statsTimer = [NSTimer scheduledTimerWithTimeInterval:20.0
                                                      repeats:YES
                                                        block:^(NSTimer *timer) {
        (void)timer;
        [weakSelf refreshStatsForce:NO];
    }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.statsTimer invalidate];
    self.statsTimer = nil;
}

- (UIView *)skinCard {
    NCLRAuth *auth = NCLRAuth.shared;
    BOOL premium = auth.token.length > 0;
    BOOL available = premium;
    NSDictionary *skin = NCLRActiveSkin();
    UIView *card = [self card];

    UILabel *title = [self eyebrow:@"皮肤"];
    NSString *detailText = premium
        ? @"导入或选择皮肤后同步到 Microsoft 账号，其他玩家看到的就是它。"
        : @"登录 Microsoft 正版账号后才能导入和同步皮肤。";
    UILabel *detail = [self label:detailText size:11.0 weight:UIFontWeightRegular
                            color:NCLRColor(0.62, 0.62, 0.64, 1.0)];
    detail.numberOfLines = 0;

    UIImageView *preview = [[UIImageView alloc] init];
    preview.translatesAutoresizingMaskIntoConstraints = NO;
    preview.backgroundColor = NCLRColor(0.12, 0.12, 0.13, 1.0);
    preview.layer.cornerRadius = 10.0;
    preview.clipsToBounds = YES;
    preview.contentMode = UIViewContentModeScaleAspectFit;
    UIImage *activeImage = skin ? [UIImage imageWithContentsOfFile:NCLRSkinPath(skin)] : nil;
    preview.image = activeImage ? NCLRSkinHeadImage(activeImage) : nil;

    UILabel *name = [self label:(skin ? (NCLRString(skin[@"name"]) ?: @"已导入皮肤")
                                     : @"还没有导入皮肤")
                            size:15.0 weight:UIFontWeightSemibold
                           color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    name.lineBreakMode = NSLineBreakByTruncatingTail;
    UILabel *model = [self label:(skin ? (NCLRSkinIsSlim(skin) ? @"细手臂（slim）" : @"经典（classic）")
                                     : @"经典（classic）")
                           size:11.0 weight:UIFontWeightRegular
                          color:NCLRColor(0.62, 0.62, 0.64, 1.0)];
    UIStackView *texts = [[UIStackView alloc] initWithArrangedSubviews:@[name, model]];
    texts.axis = UILayoutConstraintAxisVertical;
    texts.spacing = 4.0;
    UIStackView *top = [[UIStackView alloc] initWithArrangedSubviews:@[preview, texts]];
    top.axis = UILayoutConstraintAxisHorizontal;
    top.spacing = 12.0;
    top.alignment = UIStackViewAlignmentCenter;

    UISegmentedControl *variant = [[UISegmentedControl alloc] initWithItems:@[@"经典", @"细手臂"]];
    variant.selectedSegmentIndex = NCLRSkinIsSlim(skin) ? 1 : 0;
    variant.enabled = skin != nil;
    [variant addTarget:self action:@selector(skinVariantChanged:)
      forControlEvents:UIControlEventValueChanged];

    UIButton *import = [self button:@"导入皮肤（64×64 或 64×32 PNG）"
                             action:@selector(importSkinTapped) primary:YES];
    import.enabled = available;
    UIButton *apply = [self button:@"同步到 Microsoft 账号"
                            action:@selector(applySkinTapped) primary:NO];
    apply.enabled = available && skin != nil;

    UIStackView *thumbs = [[UIStackView alloc] init];
    thumbs.axis = UILayoutConstraintAxisHorizontal;
    thumbs.spacing = 8.0;
    thumbs.alignment = UIStackViewAlignmentCenter;
    for (NSDictionary *entry in NCLRSkins()) {
        UIImage *image = [UIImage imageWithContentsOfFile:NCLRSkinPath(entry) ?: @""];
        UIButton *thumb = [UIButton buttonWithType:UIButtonTypeCustom];
        thumb.translatesAutoresizingMaskIntoConstraints = NO;
        thumb.backgroundColor = NCLRColor(0.12, 0.12, 0.13, 1.0);
        thumb.layer.cornerRadius = 8.0;
        thumb.clipsToBounds = YES;
        [thumb setImage:NCLRSkinHeadImage(image) forState:UIControlStateNormal];
        thumb.imageView.contentMode = UIViewContentModeScaleAspectFit;
        thumb.accessibilityIdentifier = NCLRString(entry[@"id"]);
        if ([entry[@"id"] isEqual:skin[@"id"]]) {
            UIColor *accent = NCLRAccent();
            thumb.layer.borderWidth = 2.0;
            thumb.layer.borderColor = accent.CGColor;
        }
        [thumb addTarget:self action:@selector(skinThumbTapped:)
        forControlEvents:UIControlEventTouchUpInside];
        [thumb.widthAnchor constraintEqualToConstant:46.0].active = YES;
        [thumb.heightAnchor constraintEqualToConstant:46.0].active = YES;
        [thumbs addArrangedSubview:thumb];
    }
    UIScrollView *scroller = [[UIScrollView alloc] init];
    scroller.translatesAutoresizingMaskIntoConstraints = NO;
    scroller.showsHorizontalScrollIndicator = NO;
    [scroller addSubview:thumbs];
    thumbs.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [thumbs.leadingAnchor constraintEqualToAnchor:scroller.contentLayoutGuide.leadingAnchor],
        [thumbs.trailingAnchor constraintEqualToAnchor:scroller.contentLayoutGuide.trailingAnchor],
        [thumbs.topAnchor constraintEqualToAnchor:scroller.contentLayoutGuide.topAnchor],
        [thumbs.bottomAnchor constraintEqualToAnchor:scroller.contentLayoutGuide.bottomAnchor],
        [thumbs.heightAnchor constraintEqualToAnchor:scroller.frameLayoutGuide.heightAnchor],
        [scroller.heightAnchor constraintEqualToConstant:48.0],
    ]];
    scroller.hidden = NCLRSkins().count == 0;

    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:
        @[title, detail, top, variant, import, apply, scroller]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 10.0;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [preview.widthAnchor constraintEqualToConstant:56.0],
        [preview.heightAnchor constraintEqualToConstant:56.0],
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
    ]];
    return card;
}

/// 对应 Win 版 ProfileView 的披风下拉：不显示披风 + 账号可用披风列表。
- (UIView *)capePanelView {
    NCLRAuth *auth = NCLRAuth.shared;
    BOOL premium = auth.token.length > 0;
    UIView *card = [self card];
    UILabel *title = [self eyebrow:@"披风"];
    UILabel *value = [self label:@"不显示披风" size:15.0 weight:UIFontWeightSemibold
                           color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    value.lineBreakMode = NSLineBreakByTruncatingTail;
    UIButton *change = [self button:@"切换披风" action:@selector(capeTapped) primary:NO];
    change.enabled = premium;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[value, change]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 12.0;
    row.alignment = UIStackViewAlignmentCenter;
    [value setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                           forAxis:UILayoutConstraintAxisHorizontal];
    UILabel *detail = [self label:@"切换后同步到 Minecraft 账户，进入游戏生效。"
                             size:11.0 weight:UIFontWeightRegular
                            color:NCLRColor(0.62, 0.62, 0.64, 1.0)];
    detail.numberOfLines = 0;
    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:
        @[title, row, detail]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 8.0;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
    ]];
    self.capeValueLabel = value;
    self.capeCard = card;
    return card;
}

- (void)refreshCapeLabel {
    if (self.capeValueLabel == nil) return;
    NCLRAuth *auth = NCLRAuth.shared;
    NSDictionary *appearance = auth.uuid.length > 0 ? NCLRReadAppearance(auth.uuid) : nil;
    NSDictionary *cape = NCLRActiveTexture(appearance, @"capes");
    NSString *name = NCLRString(cape[@"alias"]);
    self.capeValueLabel.text = cape == nil ? @"不显示披风"
        : (name.length > 0 ? name : @"Minecraft 披风");
}

- (void)capeTapped {
    NCLRAuth *auth = NCLRAuth.shared;
    if (auth.token.length == 0) {
        [self showCapeMessage:@"请先在个人主页登录 Microsoft 正版账号，再选择披风。"];
        return;
    }
    NSDictionary *appearance = NCLRReadAppearance(auth.uuid);
    NSArray *capes = [appearance[@"capes"] isKindOfClass:NSArray.class]
        ? appearance[@"capes"] : @[];
    NSDictionary *active = NCLRActiveTexture(appearance, @"capes");
    NSString *activeId = NCLRString(active[@"id"]);
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择披风"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:(active == nil ? @"不显示披风 ✓" : @"不显示披风")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self applyCapeIdentifier:@""];
    }]];
    for (NSDictionary *cape in capes) {
        if (![cape isKindOfClass:NSDictionary.class]) continue;
        NSString *identifier = NCLRString(cape[@"id"]);
        if (identifier.length == 0) continue;
        NSString *alias = NCLRString(cape[@"alias"]);
        NSString *name = alias.length > 0 ? alias : @"Minecraft 披风";
        if ([identifier isEqualToString:(activeId ?: @"")]) {
            name = [name stringByAppendingString:@" ✓"];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {
            [self applyCapeIdentifier:identifier];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.capeValueLabel;
    sheet.popoverPresentationController.sourceRect = self.capeValueLabel.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)applyCapeIdentifier:(NSString *)identifier {
    NCLRAuth *auth = NCLRAuth.shared;
    // 取一次 uuid 再进 block：completion 被 auth 持有，闭包直接引用 auth 会形成告警级循环。
    NSString *uuid = auth.uuid;
    __weak typeof(self) weakSelf = self;
    [auth setCape:identifier completion:^(NSString *error) {
        NCLRAccountController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        if (error.length > 0) {
            [strongSelf showCapeMessage:error];
            return;
        }
        [strongSelf refreshCapeLabel];
        // 进游戏用的是本地缓存贴图，换披风后同步刷新，避免还穿着旧披风。
        NSDictionary *appearance = NCLRReadAppearance(uuid);
        NSDictionary *cape = NCLRActiveTexture(appearance, @"capes");
        NSString *path = NCLRTextureCache(uuid, @"cape.png");
        if (cape != nil && path.length > 0) {
            NCLRFetchTexture(cape, ^(UIImage *image) {
                if (image != nil) {
                    [UIImagePNGRepresentation(image) writeToFile:path atomically:YES];
                }
            });
        } else if (cape == nil && path.length > 0) {
            [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        }
        NSDictionary *now = NCLRActiveTexture(appearance, @"capes");
        NSString *alias = NCLRString(now[@"alias"]);
        [strongSelf showCapeMessage:(now == nil ? @"已隐藏披风"
            : [NSString stringWithFormat:@"已切换披风：%@",
                alias.length > 0 ? alias : @"Minecraft 披风"])];
    }];
}

- (void)showCapeMessage:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"披风"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)skinThumbTapped:(UIButton *)sender {
    NSString *identifier = sender.accessibilityIdentifier;
    if (identifier.length == 0) return;
    NCLRSetActiveSkin(identifier);
    [self applyActiveSkin];
}

- (void)skinVariantChanged:(UISegmentedControl *)sender {
    NSDictionary *skin = NCLRActiveSkin();
    NSString *identifier = NCLRString(skin[@"id"]);
    if (identifier.length == 0) return;
    NCLRUpdateSkinVariant(identifier, sender.selectedSegmentIndex == 1);
    [self applyActiveSkin];
}

- (void)importSkinTapped {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypePNG] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)applySkinTapped {
    [self applyActiveSkin];
}

- (void)applyActiveSkin {
    NCLRAuth *auth = NCLRAuth.shared;
    NSDictionary *skin = NCLRActiveSkin();
    NSString *path = NCLRSkinPath(skin);
    NSData *png = path ? [NSData dataWithContentsOfFile:path] : nil;
    if (png.length == 0) {
        [self showSkinMessage:@"先导入一个皮肤再应用。"];
        return;
    }
    if (auth.token.length == 0) {
        [self showSkinMessage:@"请先在个人主页登录 Microsoft 正版账号，再同步皮肤。"];
        return;
    }
    [auth uploadSkinData:png variant:(NCLRSkinIsSlim(skin) ? @"slim" : @"classic")
              completion:^(NSString *error) {
        if (error.length > 0) {
            [self showSkinMessage:error];
            return;
        }
        NCLRCacheSkinForPremium(auth.uuid, skin);
        // 同步完成后再拉一次档案，披风/皮肤状态与微软侧保持一致。
        [auth refreshAppearance:^(NSDictionary *profile) { (void)profile; }];
        [self showSkinMessage:@"已同步到 Microsoft 账号。"];
    }];
}

- (void)showSkinMessage:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"皮肤"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
        if (self.onDataChanged) self.onDataChanged();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *url = urls.firstObject;
    if (url == nil) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!NCLRSkinPngIsValid(data)) {
        [self showSkinMessage:@"皮肤必须是 64×64 或 64×32 的 PNG。"];
        return;
    }
    NSString *file = [NSString stringWithFormat:@"skin-%@.png",
                      NSUUID.UUID.UUIDString.lowercaseString];
    NSString *path = [NCLRSkinsDirectory() stringByAppendingPathComponent:file];
    if (![data writeToFile:path atomically:YES]) {
        [self showSkinMessage:@"无法保存皮肤文件。"];
        return;
    }
    NSMutableDictionary *index = NCLRSkinIndex();
    NSMutableArray *skins = index[@"skins"];
    NSDictionary *current = NCLRActiveSkin();
    [skins insertObject:@{
        @"id": file,
        @"file": file,
        @"name": [url.lastPathComponent stringByDeletingPathExtension] ?: @"皮肤",
        @"variant": NCLRSkinIsSlim(current) ? @"slim" : @"classic",
    } atIndex:0];
    index[@"skins"] = skins;
    index[@"active"] = file;
    NCLRSaveSkinIndex(index);
    [self applyActiveSkin];
}

- (void)configClientId {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Azure Client ID"
                                                                   message:@"填入你自己的 Azure Application (client) ID。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"00000000-0000-0000-0000-000000000000";
        field.text = NCLRStore.shared.clientId;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            NCLRStore *store = NCLRStore.shared;
            store.clientId = [alert.textFields.firstObject.text
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
            [store save];
            if (self.onDataChanged) self.onDataChanged();
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showLoginProgress {
    if ([self.view viewWithTag:0x4C4F47]) return;
    UIView *mask = [[UIView alloc] init];
    mask.tag = 0x4C4F47;
    mask.translatesAutoresizingMaskIntoConstraints = NO;
    mask.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = NCLRSurface();
    card.layer.cornerRadius = 18.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = NCLRBorder().CGColor;
    UILabel *title = [self label:@"登录 Microsoft 账号" size:16
                           weight:UIFontWeightSemibold color:FHMTextPrimary()];
    UILabel *status = [self label:@"正在打开 Microsoft 登录页…" size:12
                            weight:UIFontWeightMedium color:FHMTextTertiary()];
    status.tag = 0x535441;
    UIProgressView *bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    bar.tag = 0x505247;
    bar.progress = 0.06;
    bar.progressTintColor = NCLRAccent();
    bar.trackTintColor = NCLRColor(0.24, 0.24, 0.26, 1);
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:title];
    [card addSubview:status];
    [card addSubview:bar];
    [mask addSubview:card];
    [self.view addSubview:mask];
    [NSLayoutConstraint activateConstraints:@[
        [mask.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [mask.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [mask.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [mask.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [card.centerXAnchor constraintEqualToAnchor:mask.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:mask.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:300],
        [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:20],
        [status.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [status.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [status.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8],
        [bar.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [bar.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [bar.topAnchor constraintEqualToAnchor:status.bottomAnchor constant:16],
        [bar.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-22],
    ]];
    mask.alpha = 0.0;
    [UIView animateWithDuration:0.18 animations:^{ mask.alpha = 1.0; }];
}

- (void)updateLoginProgress:(CGFloat)fraction status:(NSString *)status {
    UIView *mask = [self.view viewWithTag:0x4C4F47];
    if (!mask) return;
    UIProgressView *bar = (UIProgressView *)[mask viewWithTag:0x505247];
    UILabel *label = (UILabel *)[mask viewWithTag:0x535441];
    if (status.length > 0) label.text = status;
    [bar setProgress:MAX(0.02, MIN(1.0, fraction)) animated:YES];
}

- (void)hideLoginProgress {
    UIView *mask = [self.view viewWithTag:0x4C4F47];
    if (!mask) return;
    [UIView animateWithDuration:0.18 animations:^{ mask.alpha = 0.0; }
                     completion:^(BOOL finished) { [mask removeFromSuperview]; }];
}

- (void)loginTapped {
    if (NCLRAuth.shared.token.length > 0) {
        [NCLRAuth.shared logout];
        if (self.onDataChanged) self.onDataChanged();
        return;
    }
    if (NCLRStore.shared.clientId.length == 0) {
        NCLRStore.shared.clientId = kNCLRDefaultClientID;
    }
    NCLRAuth.shared.clientId = NCLRStore.shared.clientId;
    __weak typeof(self) weakSelf = self;
    [self showLoginProgress];
    NCLRAuth.shared.progressHandler = ^(CGFloat fraction, NSString *status) {
        [weakSelf updateLoginProgress:fraction status:status];
    };
    [NCLRAuth.shared startWithBrowserClientId:NCLRStore.shared.clientId
                             presenter:self
                            completion:^(NSString *token, NSString *name, NSString *error) {
        NCLRAuth.shared.progressHandler = nil;
        [weakSelf hideLoginProgress];
        if (error) {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"登录失败"
                                                                           message:error
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [weakSelf presentViewController:alert animated:YES completion:nil];
            return;
        }
        if (weakSelf.onDataChanged) weakSelf.onDataChanged();
    }];
}
@end

@interface NCLRKeyPickerController : UIViewController
@property (nonatomic, copy) void (^onPick)(NSString *key);
+ (void)presentFrom:(UIViewController *)presenter
              title:(NSString *)title
             onPick:(void (^)(NSString *key))onPick;
@end

@implementation NCLRKeyPickerController

+ (void)presentFrom:(UIViewController *)presenter
              title:(NSString *)title
             onPick:(void (^)(NSString *key))onPick {
    NCLRKeyPickerController *picker = [[NCLRKeyPickerController alloc] init];
    picker.onPick = onPick;
    picker.title = title;
    UINavigationController *navigation =
        [[UINavigationController alloc] initWithRootViewController:picker];
    navigation.modalPresentationStyle = UIModalPresentationPageSheet;
    [presenter presentViewController:navigation animated:YES completion:nil];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = NCLRCanvas();
    self.navigationItem.title = self.title.length > 0 ? self.title : @"选择按键";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"关闭"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(close)];
    NSArray<NSArray<NSString *> *> *rows = @[
        @[@"Esc", @"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9"],
        @[@"Tab", @"Q", @"W", @"E", @"R", @"T", @"Y", @"U", @"I", @"O", @"P"],
        @[@"Shift", @"A", @"S", @"D", @"F", @"G", @"H", @"J", @"K", @"L"],
        @[@"Ctrl", @"Z", @"X", @"C", @"V", @"B", @"N", @"M"],
        @[@"键盘", @"Space", @"F1", @"F3", @"F5", @"F"],
        @[@"MouseLeft", @"MouseRight", @"MouseMiddle"],
    ];
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 7.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    for (NSArray<NSString *> *row in rows) {
        UIStackView *line = [[UIStackView alloc] init];
        line.axis = UILayoutConstraintAxisHorizontal;
        line.spacing = 6.0;
        line.distribution = UIStackViewDistributionFillEqually;
        line.translatesAutoresizingMaskIntoConstraints = NO;
        for (NSString *name in row) {
            UIButton *key = [UIButton buttonWithType:UIButtonTypeSystem];
            [key setTitle:name forState:UIControlStateNormal];
            [key setTitleColor:NCLRColor(0.95, 0.95, 0.95, 1.0) forState:UIControlStateNormal];
            key.titleLabel.font = [UIFont monospacedSystemFontOfSize:13.0 weight:UIFontWeightSemibold];
            key.backgroundColor = NCLRRaisedSurface();
            key.layer.cornerRadius = 8.0;
            [key.heightAnchor constraintEqualToConstant:44.0].active = YES;
            [key addTarget:self action:@selector(pick:) forControlEvents:UIControlEventTouchUpInside];
            [line addArrangedSubview:key];
        }
        [stack addArrangedSubview:line];
    }
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12.0],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12.0],
        [stack.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:14.0],
    ]];
}

- (void)pick:(UIButton *)sender {
    NSString *key = [sender titleForState:UIControlStateNormal];
    if (self.onPick != nil) self.onPick(key);
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

@interface NCLRKeymapController : NCLRPageController <UIDocumentPickerDelegate>
@property (nonatomic, strong) UISlider *sizeSlider;
@property (nonatomic, strong) UILabel *sizeValue;
@property (nonatomic, strong) UIButton *menuToggle;
@property (nonatomic, strong) UIStackView *sizeRow;
@property (nonatomic, strong) UISegmentedControl *sizePresetControl;
@property (nonatomic, strong) UISlider *opacitySlider;
@property (nonatomic, strong) UILabel *opacityValue;
@property (nonatomic, strong) UISegmentedControl *modeControl;
@property (nonatomic, strong) UISwitch *dynamicSwitch;
@property (nonatomic, strong) UISegmentedControl *presetControl;
@property (nonatomic, strong) UISegmentedControl *styleControl;
@property (nonatomic, strong) UISwitch *leftHandedSwitch;
@property (nonatomic, strong) UISwitch *joystickSprintSwitch;
@property (nonatomic, strong) UISlider *sensitivitySlider;
@property (nonatomic, strong) UILabel *sensitivityValue;
@property (nonatomic, strong) UISlider *deadzoneSlider;
@property (nonatomic, strong) UILabel *deadzoneValue;
@property (nonatomic, strong) UISwitch *sprintButtonSwitch;
@property (nonatomic, strong) UISwitch *iconLabelsSwitch;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UISwitch *> *visibilitySwitches;
@property (nonatomic, strong) NSMutableArray<UIButton *> *keyButtons;
@property (nonatomic, strong) UIView *preview;
@property (nonatomic, strong) UIView *grid;
@property (nonatomic, strong) UIView *selection;
@property (nonatomic, strong) UIView *resizeHandle;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIButton *> *previewButtons;
@property (nonatomic, copy) NSString *selectedKey;
@property (nonatomic, assign) CGPoint dragStartCenter;
@property (nonatomic, strong) NSLayoutConstraint *previewHeight;
@property (nonatomic, strong) UIView *previewCard;
@property (nonatomic, strong) UIButton *canvasClose;
@property (nonatomic, strong) UIButton *undoTool;
@property (nonatomic, strong) UIButton *redoTool;
@property (nonatomic, strong) UIButton *gridTool;
@property (nonatomic, strong) UIView *touchSettings;
@property (nonatomic, strong) UIStackView *editorWorkspace;
@property (nonatomic, strong) UIView *editorInspector;
@property (nonatomic, strong) NSLayoutConstraint *inspectorWidth;
@property (nonatomic, strong) UISlider *gyroSlider;
@property (nonatomic, strong) UISegmentedControl *gyroSourceControl;
@property (nonatomic, strong) UISlider *gyroDeadzoneSlider;
@property (nonatomic, strong) UILabel *gyroDeadzoneValue;
@property (nonatomic, strong) UISwitch *gyroInvertXSwitch;
@property (nonatomic, strong) UISwitch *gyroInvertYSwitch;
@property (nonatomic, strong) UISwitch *gamepadEnabledSwitch;
@property (nonatomic, strong) UISwitch *hapticEnabledSwitch;
@property (nonatomic, strong) UISlider *hapticIntensitySlider;
@property (nonatomic, strong) UILabel *hapticIntensityValue;
@property (nonatomic, strong) UISlider *hapticSharpnessSlider;
@property (nonatomic, strong) UILabel *hapticSharpnessValue;
@property (nonatomic, strong) UIButton *hapticTestButton;
@property (nonatomic, strong) UISlider *stickDeadzoneSlider;
@property (nonatomic, strong) UILabel *stickDeadzoneValue;
@property (nonatomic, strong) UISlider *stickSensitivitySlider;
@property (nonatomic, strong) UILabel *stickSensitivityValue;
@property (nonatomic, strong) UISlider *stickCurveSlider;
@property (nonatomic, strong) UILabel *stickCurveValue;
@property (nonatomic, strong) UISwitch *hudHiddenSwitch;
@property (nonatomic, strong) UISwitch *mouseInvertXSwitch;
@property (nonatomic, strong) UISwitch *mouseInvertYSwitch;
@property (nonatomic, strong) UISwitch *mouseSwapAxesSwitch;
@property (nonatomic, strong) UISlider *mouseSensitivitySlider;
@property (nonatomic, strong) UILabel *mouseSensitivityValue;
@property (nonatomic, strong) UILabel *gyroValue;
@property (nonatomic, strong) UILabel *canvasStatus;
@property (nonatomic, assign) BOOL canvasFullscreen;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *undoStack;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *redoStack;
@property (nonatomic, strong) NSDictionary *gestureStartPositions;
@property (nonatomic, strong) UILabel *keyEditTitle;
@property (nonatomic, strong) UISlider *keySizeSlider;
@property (nonatomic, strong) UISlider *keyWidthSlider;
@property (nonatomic, strong) UISegmentedControl *triggerControl;
@property (nonatomic, strong) UISwitch *swipeThroughSwitch;
@property (nonatomic, strong) UIButton *deleteKeyButton;
@property (nonatomic, strong) UISegmentedControl *layoutScreenControl;
@property (nonatomic, strong) UISlider *keyXSlider;
@property (nonatomic, strong) UISlider *keyYSlider;
@property (nonatomic, strong) UILabel *keyCoordinates;
@property (nonatomic, strong) UILabel *keySizeValue;
@property (nonatomic, strong) UILabel *keyWidthValue;
@property (nonatomic, strong) UISwitch *keyVisibleSwitch;
@end

@interface NCLRSettingsController : NCLRPageController
@property (nonatomic, strong) UILabel *downloadConcurrencyValue;
@end

@implementation NCLRSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    [self setupPage];
    [self.stack addArrangedSubview:[self headerWithTitle:@"设置" subtitle:@"外观、下载与关于"
                                             actionTitle:nil action:nil]];

    UIView *theme = [self card];
    UILabel *themeTitle = [self eyebrow:@"外观"];
    UILabel *themeText = [self label:@"选择启动器的跟随系统、深色或浅色配色，设置会保存。"
                                size:12.0 weight:UIFontWeightRegular
                               color:NCLRColor(0.70, 0.70, 0.70, 1.0)];
    UISegmentedControl *themeControl = [[UISegmentedControl alloc]
        initWithItems:@[@"跟随系统", @"深色", @"浅色"]];
    themeControl.selectedSegmentIndex = NCLRThemeModeValue;
    [themeControl addTarget:self action:@selector(themeChanged:) forControlEvents:UIControlEventValueChanged];
    UIStackView *themeStack = [[UIStackView alloc] initWithArrangedSubviews:@[themeTitle, themeText, themeControl]];
    themeStack.axis = UILayoutConstraintAxisVertical;
    themeStack.spacing = 8.0;
    themeStack.translatesAutoresizingMaskIntoConstraints = NO;
    [theme addSubview:themeStack];
    [NSLayoutConstraint activateConstraints:@[
        [themeStack.leadingAnchor constraintEqualToAnchor:theme.leadingAnchor constant:16.0],
        [themeStack.trailingAnchor constraintEqualToAnchor:theme.trailingAnchor constant:-16.0],
        [themeStack.topAnchor constraintEqualToAnchor:theme.topAnchor constant:14.0],
        [themeStack.bottomAnchor constraintEqualToAnchor:theme.bottomAnchor constant:-14.0],
    ]];
    [self.stack addArrangedSubview:theme];

    UIView *downloads = [self card];
    UILabel *downloadsTitle = [self eyebrow:@"资源下载"];
    NSInteger savedConcurrency = NCLRResourceDownloadConcurrency();
    UILabel *concurrencyValue = [self label:[NSString stringWithFormat:@"%ld 路（固定）", (long)savedConcurrency]
                                       size:12.0 weight:UIFontWeightSemibold
                                      color:NCLRAccent()];
    self.downloadConcurrencyValue = concurrencyValue;
    concurrencyValue.textAlignment = NSTextAlignmentRight;
    UIStackView *concurrencyHeader = [[UIStackView alloc] initWithArrangedSubviews:@[downloadsTitle, concurrencyValue]];
    concurrencyHeader.axis = UILayoutConstraintAxisHorizontal;
    concurrencyHeader.alignment = UIStackViewAlignmentCenter;
    concurrencyHeader.translatesAutoresizingMaskIntoConstraints = NO;
    UISlider *concurrencySlider = [[UISlider alloc] init];
    concurrencySlider.minimumValue = 1.0;
    concurrencySlider.maximumValue = 64.0;
    concurrencySlider.value = (float)savedConcurrency;
    concurrencySlider.minimumTrackTintColor = NCLRAccent();
    // 并发现在是固定最大值，滑杆只用来展示当前档位，不再接受拖动。
    concurrencySlider.enabled = NO;
    concurrencySlider.translatesAutoresizingMaskIntoConstraints = NO;
    concurrencySlider.accessibilityLabel = @"资源下载并发数（固定最大）";
    concurrencySlider.accessibilityValue = [NSString stringWithFormat:@"%ld", (long)savedConcurrency];
    [concurrencySlider addTarget:self action:@selector(downloadConcurrencyChanged:)
                forControlEvents:UIControlEventValueChanged];
    UILabel *concurrencyHint = [self label:@"固定 64 路并发（最大值）。资源下载不再按设置降速，网络或设备跟不上时由系统自行排队。"
                                      size:11.0 weight:UIFontWeightRegular
                                     color:NCLRColor(0.58, 0.58, 0.58, 1.0)];
    UIStackView *downloadsStack = [[UIStackView alloc] initWithArrangedSubviews:
        @[concurrencyHeader, concurrencySlider, concurrencyHint]];
    downloadsStack.axis = UILayoutConstraintAxisVertical;
    downloadsStack.spacing = 7.0;
    downloadsStack.translatesAutoresizingMaskIntoConstraints = NO;
    [downloads addSubview:downloadsStack];
    [NSLayoutConstraint activateConstraints:@[
        [downloadsStack.leadingAnchor constraintEqualToAnchor:downloads.leadingAnchor constant:16.0],
        [downloadsStack.trailingAnchor constraintEqualToAnchor:downloads.trailingAnchor constant:-16.0],
        [downloadsStack.topAnchor constraintEqualToAnchor:downloads.topAnchor constant:14.0],
        [downloadsStack.bottomAnchor constraintEqualToAnchor:downloads.bottomAnchor constant:-14.0],
    ]];
    [self.stack addArrangedSubview:downloads];


    UIView *motion = [self card];
    UILabel *motionTitle = [self eyebrow:@"界面动效"];
    UILabel *motionText = [self label:@"开启后，切换页面时使用动态高斯模糊过渡；关闭后保留轻量滑动动画，以降低图形渲染开销。"
                                 size:12.0 weight:UIFontWeightRegular
                                color:NCLRColor(0.70, 0.70, 0.70, 1.0)];
    UISwitch *motionSwitch = [[UISwitch alloc] init];
    motionSwitch.on = NCLRPageTransitionBlurEnabled();
    motionSwitch.onTintColor = NCLRAccent();
    motionSwitch.accessibilityLabel = @"页面切换模糊效果";
    [motionSwitch addTarget:self action:@selector(pageBlurChanged:)
            forControlEvents:UIControlEventValueChanged];
    UIStackView *motionRow = [[UIStackView alloc] initWithArrangedSubviews:@[motionTitle, motionText]];
    motionRow.axis = UILayoutConstraintAxisVertical;
    motionRow.spacing = 6.0;
    motionRow.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *motionContent = [[UIView alloc] init];
    motionContent.translatesAutoresizingMaskIntoConstraints = NO;
    [motionContent addSubview:motionRow];
    [motionContent addSubview:motionSwitch];
    motionSwitch.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [motionRow.leadingAnchor constraintEqualToAnchor:motionContent.leadingAnchor],
        [motionRow.trailingAnchor constraintEqualToAnchor:motionSwitch.leadingAnchor constant:-14.0],
        [motionRow.topAnchor constraintEqualToAnchor:motionContent.topAnchor],
        [motionRow.bottomAnchor constraintEqualToAnchor:motionContent.bottomAnchor],
        [motionSwitch.trailingAnchor constraintEqualToAnchor:motionContent.trailingAnchor],
        [motionSwitch.centerYAnchor constraintEqualToAnchor:motionContent.centerYAnchor],
    ]];
    UIStackView *motionStack = [[UIStackView alloc] initWithArrangedSubviews:@[motionContent]];
    motionStack.axis = UILayoutConstraintAxisVertical;
    motionStack.translatesAutoresizingMaskIntoConstraints = NO;
    [motion addSubview:motionStack];
    [NSLayoutConstraint activateConstraints:@[
        [motionStack.leadingAnchor constraintEqualToAnchor:motion.leadingAnchor constant:16.0],
        [motionStack.trailingAnchor constraintEqualToAnchor:motion.trailingAnchor constant:-16.0],
        [motionStack.topAnchor constraintEqualToAnchor:motion.topAnchor constant:14.0],
        [motionStack.bottomAnchor constraintEqualToAnchor:motion.bottomAnchor constant:-14.0],
    ]];
    [self.stack addArrangedSubview:motion];

    UIView *about = [self card];
    UILabel *aboutTitle = [self eyebrow:@"关于"];
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"—";
    NSString *build = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"—";
    UILabel *aboutText = [self label:[NSString stringWithFormat:
        @"繁花梦启动器 · iOS 版\n版本 %@（Build %@）\n基于 NCLR（作者 ZRXMAXLNX、可心）\nMinecraft 是 Mojang / Microsoft 的产品；本项目不是官方产品。",
        version, build]
                                  size:11.0 weight:UIFontWeightRegular
                                 color:NCLRColor(0.65, 0.65, 0.65, 1.0)];
    UIStackView *aboutStack = [[UIStackView alloc] initWithArrangedSubviews:@[aboutTitle, aboutText]];
    aboutStack.axis = UILayoutConstraintAxisVertical;
    aboutStack.spacing = 6.0;
    aboutStack.translatesAutoresizingMaskIntoConstraints = NO;
    [about addSubview:aboutStack];
    [NSLayoutConstraint activateConstraints:@[
        [aboutStack.leadingAnchor constraintEqualToAnchor:about.leadingAnchor constant:16.0],
        [aboutStack.trailingAnchor constraintEqualToAnchor:about.trailingAnchor constant:-16.0],
        [aboutStack.topAnchor constraintEqualToAnchor:about.topAnchor constant:14.0],
        [aboutStack.bottomAnchor constraintEqualToAnchor:about.bottomAnchor constant:-14.0],
    ]];
    [self.stack addArrangedSubview:about];

    // 与 Win 版关于页相同的两个入口，正文在官网页面上维护，避免两端协议文案漂移。
    UIButton *terms = [self button:@"用户协议" action:@selector(openTerms) primary:NO];
    UIButton *privacy = [self button:@"隐私政策" action:@selector(openPrivacy) primary:NO];
    UIStackView *legal = [[UIStackView alloc] initWithArrangedSubviews:@[terms, privacy]];
    legal.axis = UILayoutConstraintAxisHorizontal;
    legal.spacing = 10.0;
    legal.distribution = UIStackViewDistributionFillEqually;
    [self.stack addArrangedSubview:legal];

    UIButton *keymap = [self button:@"触控界面" action:@selector(openKeymap) primary:NO];
    [self.stack addArrangedSubview:keymap];

    UIButton *clear = [self button:@"清除本地启动器数据" action:@selector(clearData) primary:NO];
    clear.backgroundColor = [UIColor colorWithRed:0.75 green:0.12 blue:0.12 alpha:0.10];
    [clear setTitleColor:[UIColor colorWithRed:0.75 green:0.12 blue:0.12 alpha:1.0]
                forState:UIControlStateNormal];
    [self.stack addArrangedSubview:clear];
}

- (void)pageBlurChanged:(UISwitch *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn
                                               forKey:kNCLRPageTransitionBlurKey];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:NCLRPageTransitionBlurPreferenceChangedNotification
                      object:nil];
}

- (void)downloadConcurrencyChanged:(UISlider *)sender {
    NSInteger value = (NSInteger)lroundf(sender.value);
    sender.value = (float)value;
    [[NSUserDefaults standardUserDefaults] setInteger:value forKey:kNCLRResourceConcurrencyKey];
    sender.accessibilityValue = [NSString stringWithFormat:@"%ld", (long)value];
    self.downloadConcurrencyValue.text = [NSString stringWithFormat:@"%ld 路", (long)value];
}

- (void)themeChanged:(UISegmentedControl *)control {
    UIWindow *window = self.view.window;
    NCLRThemeSet((NCLRThemeMode)control.selectedSegmentIndex, window.traitCollection);
    window.overrideUserInterfaceStyle = NCLRThemeOverrideStyle();
    NCLRThemeResolveFromTraitCollection(window.traitCollection);
    Class rootClass = NSClassFromString(@"NCLRRootController");
    if (rootClass != Nil) {
        NSInteger page = [[window.rootViewController valueForKey:@"page"] integerValue];
        id root = [[rootClass alloc] init];
        [root setValue:@(page) forKey:@"initialPage"];
        window.rootViewController = root;
    }
}

- (void)openKeymap {
    NCLRKeymapController *controller = [[NCLRKeymapController alloc] init];
    controller.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:controller animated:YES completion:nil];
}

- (void)openTerms {
    [self openLegalURL:@"https://mc.mcfhm.cn/terms.html" title:@"用户协议"];
}

- (void)openPrivacy {
    [self openLegalURL:@"https://mc.mcfhm.cn/privacy.html" title:@"隐私政策"];
}

- (void)openLegalURL:(NSString *)urlString title:(NSString *)title {
    NSURL *url = [NSURL URLWithString:urlString];
    if (url == nil) {
        [self showLegalError:title];
        return;
    }
    [[UIApplication sharedApplication] openURL:url options:@{}
        completionHandler:^(BOOL success) {
        if (success) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showLegalError:title];
        });
    }];
}

- (void)showLegalError:(NSString *)title {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:@"无法打开该页面，请检查网络后重试。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)clearData {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"清除本地数据"
                                                                   message:@"会删除启动器配置、版本记录和模组文件，且不可恢复。游戏资源请到首页重新校验。"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"清除" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            [[NSFileManager defaultManager] removeItemAtPath:NCLRStore.shared.configPath error:nil];
            [[NSFileManager defaultManager] removeItemAtPath:NCLRStore.shared.modsDirectory error:nil];
            [[NSFileManager defaultManager] removeItemAtPath:NCLRStore.shared.versionsDirectory error:nil];
            [NCLRStore.shared.versions removeAllObjects];
            [NCLRStore.shared.mods removeAllObjects];
            [NCLRStore.shared save];
            if (self.onDataChanged) self.onDataChanged();
        }]];
    alert.popoverPresentationController.sourceView = self.view;
    alert.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),
                                                                 CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:alert animated:YES completion:nil];
}
@end

@interface NCLRKeyCanvas : UIView
@property (nonatomic, copy) void (^layoutKeys)(void);
@end

@implementation NCLRKeyCanvas
- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.layoutKeys) self.layoutKeys();
}
@end

@interface NCLRGridOverlay : UIView
@end
@implementation NCLRGridOverlay
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextSetStrokeColorWithColor(ctx, [NCLRBorder() colorWithAlphaComponent:0.55].CGColor);
    CGContextSetLineWidth(ctx, 0.5);
    for (NSInteger i = 1; i < 10; i++) {
        CGFloat x = CGRectGetWidth(rect) * i / 10.0;
        CGFloat y = CGRectGetHeight(rect) * i / 10.0;
        CGContextMoveToPoint(ctx, x, 0); CGContextAddLineToPoint(ctx, x, CGRectGetHeight(rect));
        CGContextMoveToPoint(ctx, 0, y); CGContextAddLineToPoint(ctx, CGRectGetWidth(rect), y);
    }
    CGContextStrokePath(ctx);
    CGContextSetStrokeColorWithColor(ctx, NCLRBorder().CGColor);
    CGContextMoveToPoint(ctx, CGRectGetMidX(rect), 0);
    CGContextAddLineToPoint(ctx, CGRectGetMidX(rect), CGRectGetHeight(rect));
    CGContextMoveToPoint(ctx, 0, CGRectGetMidY(rect));
    CGContextAddLineToPoint(ctx, CGRectGetWidth(rect), CGRectGetMidY(rect));
    CGContextStrokePath(ctx);
}
@end

@implementation NCLRKeymapController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = NCLRColor(0.02, 0.02, 0.02, 1.0);
    self.scroll.delaysContentTouches = NO;
    self.scroll.canCancelContentTouches = YES;
    self.keyButtons = [NSMutableArray array];
    self.visibilitySwitches = [NSMutableDictionary dictionary];
    self.previewButtons = [NSMutableDictionary dictionary];
    self.undoStack = [NSMutableArray array];
    self.redoStack = [NSMutableArray array];
    [self setupPage];
    self.view.backgroundColor = NCLRCanvas();
    self.stack.spacing = 12;
    [self.stack addArrangedSubview:[self headerWithTitle:@"触控编辑"
                                                subtitle:@"拖动按键调整位置，接入键鼠或 DualSense 时自动隐藏触控键"
                                             actionTitle:nil action:nil]];

    UIView *menu = [self card];
    self.menuToggle = [self button:@"触控设置  ▾" action:@selector(toggleMenu) primary:NO];
    self.menuToggle.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    self.menuToggle.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    self.sizePresetControl = [[UISegmentedControl alloc] initWithItems:@[@"小", @"标准", @"大"]];
    CGFloat currentSize = NCLRKeymap.shared.buttonSize;
    self.sizePresetControl.selectedSegmentIndex = currentSize <= 0.88 ? 0 : (currentSize >= 1.12 ? 2 : 1);
    [self.sizePresetControl addTarget:self action:@selector(sizePresetChanged:)
                     forControlEvents:UIControlEventValueChanged];

    UILabel *sizeLabel = [self label:@"按键大小" size:12.0 weight:UIFontWeightSemibold
                               color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.sizeSlider = [[UISlider alloc] init];
    self.sizeSlider.translatesAutoresizingMaskIntoConstraints = NO;
    self.sizeSlider.minimumValue = 0.5f;
    self.sizeSlider.maximumValue = 2.5f;
    self.sizeSlider.value = NCLRKeymap.shared.buttonSize;
    self.sizeSlider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
    [self.sizeSlider addTarget:self action:@selector(sizeChanged:)
              forControlEvents:UIControlEventValueChanged];
    self.sizeValue = [self label:[NSString stringWithFormat:@"%.2fx", NCLRKeymap.shared.buttonSize]
                            size:11.0 weight:UIFontWeightSemibold
                           color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    self.sizeValue.textAlignment = NSTextAlignmentRight;
    self.sizeRow = [[UIStackView alloc] initWithArrangedSubviews:@[sizeLabel, self.sizeSlider, self.sizeValue]];
    self.sizeRow.axis = UILayoutConstraintAxisHorizontal;
    self.sizeRow.spacing = 10.0;
    self.sizeRow.alignment = UIStackViewAlignmentCenter;
    self.sizeRow.translatesAutoresizingMaskIntoConstraints = NO;
    [self.sizeValue.widthAnchor constraintEqualToConstant:48.0].active = YES;

    UILabel *opacityLabel = [self label:@"按钮透明度" size:12.0 weight:UIFontWeightSemibold
                                  color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.opacitySlider = [[UISlider alloc] init];
    self.opacitySlider.translatesAutoresizingMaskIntoConstraints = NO;
    self.opacitySlider.minimumValue = 0.15f;
    self.opacitySlider.maximumValue = 1.0f;
    self.opacitySlider.value = NCLRKeymap.shared.opacity;
    self.opacitySlider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
    [self.opacitySlider addTarget:self action:@selector(opacityChanged:)
                 forControlEvents:UIControlEventValueChanged];
    self.opacityValue = [self label:[NSString stringWithFormat:@"%.0f%%", NCLRKeymap.shared.opacity * 100.0]
                                size:11.0 weight:UIFontWeightSemibold
                               color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    self.opacityValue.textAlignment = NSTextAlignmentRight;
    UIStackView *opacityRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[opacityLabel, self.opacitySlider, self.opacityValue]];
    opacityRow.axis = UILayoutConstraintAxisHorizontal;
    opacityRow.spacing = 10.0;
    opacityRow.alignment = UIStackViewAlignmentCenter;
    opacityRow.translatesAutoresizingMaskIntoConstraints = NO;
    [self.opacityValue.widthAnchor constraintEqualToConstant:48.0].active = YES;

    self.modeControl = [[UISegmentedControl alloc] initWithItems:
        @[@"摇杆 + 准星", @"摇杆 + 点按", @"方向键"]];
    NSInteger modeIndex = [@[@"crosshair", @"tap", @"dpad"] indexOfObject:NCLRKeymap.shared.touchMode];
    self.modeControl.selectedSegmentIndex = modeIndex == NSNotFound ? 0 : modeIndex;
    [self.modeControl addTarget:self action:@selector(modeChanged:)
               forControlEvents:UIControlEventValueChanged];

    UILabel *dynamicLabel = [self label:@"动态摇杆" size:12.0 weight:UIFontWeightSemibold
                                  color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.dynamicSwitch = [[UISwitch alloc] init];
    self.dynamicSwitch.on = NCLRKeymap.shared.dynamicJoystick;
    [self.dynamicSwitch addTarget:self action:@selector(dynamicChanged:)
                 forControlEvents:UIControlEventValueChanged];
    UIView *dynamicSpacer = [[UIView alloc] init];
    UIStackView *dynamicRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[dynamicLabel, dynamicSpacer, self.dynamicSwitch]];
    dynamicRow.axis = UILayoutConstraintAxisHorizontal;
    dynamicRow.alignment = UIStackViewAlignmentCenter;
    UILabel *leftLabel = [self label:@"左手模式" size:12.0 weight:UIFontWeightSemibold
                               color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.leftHandedSwitch = [[UISwitch alloc] init];
    self.leftHandedSwitch.on = NCLRKeymap.shared.leftHanded;
    [self.leftHandedSwitch addTarget:self action:@selector(leftHandedChanged:)
                    forControlEvents:UIControlEventValueChanged];
    UIView *leftSpacer = [[UIView alloc] init];
    UIStackView *leftRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[leftLabel, leftSpacer, self.leftHandedSwitch]];
    leftRow.axis = UILayoutConstraintAxisHorizontal;
    leftRow.alignment = UIStackViewAlignmentCenter;

    UILabel *sprintLabel = [self label:@"摇杆冲刺" size:12.0 weight:UIFontWeightSemibold
                                 color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.joystickSprintSwitch = [[UISwitch alloc] init];
    self.joystickSprintSwitch.on = NCLRKeymap.shared.joystickSprint;
    [self.joystickSprintSwitch addTarget:self action:@selector(joystickSprintChanged:)
                        forControlEvents:UIControlEventValueChanged];
    UIView *sprintSpacer = [[UIView alloc] init];
    UIStackView *sprintRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[sprintLabel, sprintSpacer, self.joystickSprintSwitch]];
    sprintRow.axis = UILayoutConstraintAxisHorizontal;
    sprintRow.alignment = UIStackViewAlignmentCenter;

    UILabel *sensitivityLabel = [self label:@"视角灵敏度" size:12.0 weight:UIFontWeightSemibold
                                      color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.sensitivitySlider = [[UISlider alloc] init];
    self.sensitivitySlider.minimumValue = 0.4f;
    self.sensitivitySlider.maximumValue = 2.5f;
    self.sensitivitySlider.value = NCLRKeymap.shared.sensitivity;
    self.sensitivitySlider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
    [self.sensitivitySlider addTarget:self action:@selector(sensitivityChanged:)
                     forControlEvents:UIControlEventValueChanged];
    self.sensitivityValue = [self label:[NSString stringWithFormat:@"%.1fx", NCLRKeymap.shared.sensitivity]
                                  size:11.0 weight:UIFontWeightSemibold
                                 color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    self.sensitivityValue.textAlignment = NSTextAlignmentRight;
    UIStackView *sensitivityRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[sensitivityLabel, self.sensitivitySlider, self.sensitivityValue]];
    sensitivityRow.axis = UILayoutConstraintAxisHorizontal;
    sensitivityRow.spacing = 10.0;
    sensitivityRow.alignment = UIStackViewAlignmentCenter;
    [self.sensitivityValue.widthAnchor constraintEqualToConstant:44.0].active = YES;
    UILabel *deadzoneLabel = [self label:@"摇杆死区" size:12.0 weight:UIFontWeightSemibold
                                    color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.deadzoneSlider = [[UISlider alloc] init];
    self.deadzoneSlider.minimumValue = 0.05f;
    self.deadzoneSlider.maximumValue = 0.35f;
    self.deadzoneSlider.value = NCLRKeymap.shared.joystickDeadzone;
    self.deadzoneSlider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
    [self.deadzoneSlider addTarget:self action:@selector(deadzoneChanged:)
                  forControlEvents:UIControlEventValueChanged];
    self.deadzoneValue = [self label:[NSString stringWithFormat:@"%.0f%%", NCLRKeymap.shared.joystickDeadzone * 100.0]
                                  size:11.0 weight:UIFontWeightSemibold
                                 color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    self.deadzoneValue.textAlignment = NSTextAlignmentRight;
    UIStackView *deadzoneRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[deadzoneLabel, self.deadzoneSlider, self.deadzoneValue]];
    deadzoneRow.axis = UILayoutConstraintAxisHorizontal;
    deadzoneRow.spacing = 10.0;
    deadzoneRow.alignment = UIStackViewAlignmentCenter;
    [self.deadzoneValue.widthAnchor constraintEqualToConstant:44.0].active = YES;

    UILabel *sprintButtonLabel = [self label:@"显示冲刺键" size:12.0 weight:UIFontWeightSemibold
                                        color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.sprintButtonSwitch = [[UISwitch alloc] init];
    self.sprintButtonSwitch.on = NCLRKeymap.shared.sprintButton;
    [self.sprintButtonSwitch addTarget:self action:@selector(sprintButtonChanged:)
                      forControlEvents:UIControlEventValueChanged];
    UIView *sprintButtonSpacer = [[UIView alloc] init];
    UIStackView *sprintButtonRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[sprintButtonLabel, sprintButtonSpacer, self.sprintButtonSwitch]];
    sprintButtonRow.axis = UILayoutConstraintAxisHorizontal;
    sprintButtonRow.alignment = UIStackViewAlignmentCenter;
    UILabel *iconLabelsLabel = [self label:@"图标标签" size:12.0 weight:UIFontWeightSemibold
                                     color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.iconLabelsSwitch = [[UISwitch alloc] init];
    self.iconLabelsSwitch.on = NCLRKeymap.shared.iconLabels;
    [self.iconLabelsSwitch addTarget:self action:@selector(iconLabelsChanged:)
                    forControlEvents:UIControlEventValueChanged];
    UIView *iconLabelsSpacer = [[UIView alloc] init];
    UIStackView *iconLabelsRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[iconLabelsLabel, iconLabelsSpacer, self.iconLabelsSwitch]];
    iconLabelsRow.axis = UILayoutConstraintAxisHorizontal;
    iconLabelsRow.alignment = UIStackViewAlignmentCenter;
    self.presetControl = [[UISegmentedControl alloc] initWithItems:@[@"FCL", @"经典", @"极简"]];
    self.presetControl.selectedSegmentIndex = 0;
    [self.presetControl addTarget:self action:@selector(presetChanged:)
                 forControlEvents:UIControlEventValueChanged];
    self.styleControl = [[UISegmentedControl alloc] initWithItems:@[@"圆盘", @"方框", @"极简"]];
    self.styleControl.selectedSegmentIndex = NCLRKeymap.shared.buttonStyle;
    [self.styleControl addTarget:self action:@selector(styleChanged:)
                forControlEvents:UIControlEventValueChanged];
    UIStackView *settings = [[UIStackView alloc] initWithArrangedSubviews:
        @[self.styleControl, self.sizeRow, opacityRow,
          self.modeControl, dynamicRow, leftRow, sprintRow, sensitivityRow, deadzoneRow, sprintButtonRow, iconLabelsRow]];
    settings.axis = UILayoutConstraintAxisVertical;
    settings.spacing = 8.0;
    settings.hidden = YES;
    self.touchSettings = settings;
    UIStackView *menuStack = [[UIStackView alloc] initWithArrangedSubviews:@[self.menuToggle, settings]];
    menuStack.axis = UILayoutConstraintAxisVertical;
    menuStack.spacing = 8.0;
    menuStack.translatesAutoresizingMaskIntoConstraints = NO;
    [menu addSubview:menuStack];
    [NSLayoutConstraint activateConstraints:@[
        [menuStack.leadingAnchor constraintEqualToAnchor:menu.leadingAnchor constant:12.0],
        [menuStack.trailingAnchor constraintEqualToAnchor:menu.trailingAnchor constant:-12.0],
        [menuStack.topAnchor constraintEqualToAnchor:menu.topAnchor constant:10.0],
        [menuStack.bottomAnchor constraintEqualToAnchor:menu.bottomAnchor constant:-10.0],
    ]];
    UIView *previewCard = [self card];
    self.canvasStatus = [self label:@"触控布局" size:15 weight:UIFontWeightSemibold
                              color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.canvasStatus.lineBreakMode = NSLineBreakByTruncatingTail;
    self.undoTool = [self canvasTool:@"arrow.uturn.backward" label:@"撤销" action:@selector(undoTapped)];
    self.redoTool = [self canvasTool:@"arrow.uturn.forward" label:@"重做" action:@selector(redoTapped)];
    UIButton *keyboardTool = [self canvasTool:@"keyboard" label:@"编辑系统键盘按钮位置"
                                       action:@selector(editKeyboardOverlay)];
    self.gridTool = [self canvasTool:@"grid" label:@"显示或隐藏网格" action:@selector(toggleGrid)];
    self.canvasClose = [self canvasTool:@"arrow.up.left.and.arrow.down.right" label:@"全屏编辑" action:@selector(toggleCanvas)];
    UIButton *more = [self canvasTool:@"ellipsis" label:@"更多布局操作" action:NULL];
    __weak typeof(self) weakEditor = self;
    more.menu = [UIMenu menuWithChildren:@[
        [UIAction actionWithTitle:@"添加触控键" image:[UIImage systemImageNamed:@"plus"] identifier:nil
                         handler:^(__kindof UIAction *action) { [weakEditor addKeyTapped]; }],
        [UIAction actionWithTitle:@"导入布局" image:[UIImage systemImageNamed:@"square.and.arrow.down"] identifier:nil
                         handler:^(__kindof UIAction *action) { [weakEditor importKeymap]; }],
        [UIAction actionWithTitle:@"导出布局" image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil
                         handler:^(__kindof UIAction *action) { [weakEditor exportKeymap]; }],
        [UIAction actionWithTitle:@"重置布局" image:[UIImage systemImageNamed:@"arrow.counterclockwise"] identifier:nil
                         handler:^(__kindof UIAction *action) { [weakEditor resetLayoutTapped]; }],
    ]];
    more.showsMenuAsPrimaryAction = YES;
    UIButton *addKeyTool = [self canvasTool:@"plus" label:@"添加触控键" action:@selector(addKeyTapped)];
    UIStackView *toolbar = [[UIStackView alloc] initWithArrangedSubviews:
        @[self.canvasStatus, self.undoTool, self.redoTool, addKeyTool, keyboardTool,
          self.gridTool, self.canvasClose, more]];
    toolbar.alignment = UIStackViewAlignmentCenter;
    toolbar.spacing = 2;
    toolbar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.canvasStatus setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                       forAxis:UILayoutConstraintAxisHorizontal];
    [self updateCanvasTools];
    NCLRKeyCanvas *keyCanvas = [[NCLRKeyCanvas alloc] init];
    __weak typeof(self) weakLayout = self;
    keyCanvas.layoutKeys = ^{ [weakLayout layoutPreviewKeys]; };
    self.preview = keyCanvas;
    self.preview.translatesAutoresizingMaskIntoConstraints = NO;
    self.preview.backgroundColor = NCLRSunkenSurface();
    self.preview.layer.cornerRadius = 12.0;
    self.preview.clipsToBounds = YES;
    self.layoutScreenControl = [[UISegmentedControl alloc] initWithItems:@[@"游戏内", @"背包", @"暂停"]];
    self.layoutScreenControl.translatesAutoresizingMaskIntoConstraints = NO;
    self.layoutScreenControl.selectedSegmentIndex = 0;
    self.layoutScreenControl.accessibilityLabel = @"选择触控布局界面";
    [self.layoutScreenControl addTarget:self action:@selector(layoutScreenChanged)
                       forControlEvents:UIControlEventValueChanged];
    [previewCard addSubview:toolbar];
    [previewCard addSubview:self.layoutScreenControl];
    [previewCard addSubview:self.preview];
    self.previewCard = previewCard;
    self.previewHeight = [self.preview.heightAnchor constraintEqualToConstant:200.0];
    [NSLayoutConstraint activateConstraints:@[
        [toolbar.leadingAnchor constraintEqualToAnchor:previewCard.leadingAnchor constant:12],
        [toolbar.trailingAnchor constraintEqualToAnchor:previewCard.trailingAnchor constant:-8],
        [toolbar.topAnchor constraintEqualToAnchor:previewCard.topAnchor constant:4],
        [self.preview.centerXAnchor constraintEqualToAnchor:previewCard.centerXAnchor],
        [self.layoutScreenControl.leadingAnchor constraintEqualToAnchor:toolbar.leadingAnchor],
        [self.layoutScreenControl.trailingAnchor constraintEqualToAnchor:toolbar.trailingAnchor],
        [self.layoutScreenControl.topAnchor constraintEqualToAnchor:toolbar.bottomAnchor constant:2],
        [self.preview.topAnchor constraintEqualToAnchor:self.layoutScreenControl.bottomAnchor constant:8],
        [self.preview.widthAnchor constraintLessThanOrEqualToAnchor:previewCard.widthAnchor constant:-24.0],
        [self.preview.bottomAnchor constraintEqualToAnchor:previewCard.bottomAnchor constant:-10.0],
        self.previewHeight,
    ]];
    NSLayoutConstraint *previewAspect = [self.preview.widthAnchor constraintEqualToAnchor:self.preview.heightAnchor multiplier:16.0 / 9.0];
    previewAspect.priority = 999.0;
    previewAspect.active = YES;
    self.grid = [[NCLRGridOverlay alloc] initWithFrame:self.preview.bounds];
    self.grid.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.grid.userInteractionEnabled = NO;
    self.grid.backgroundColor = UIColor.clearColor;
    [self.preview addSubview:self.grid];
    [self updateCanvasTools];

    self.selection = [[UIView alloc] initWithFrame:CGRectZero];
    self.selection.userInteractionEnabled = NO;
    self.selection.backgroundColor = [NCLRAccent() colorWithAlphaComponent:0.16];
    self.selection.layer.cornerRadius = 10.0;
    self.selection.hidden = YES;
    [self.preview addSubview:self.selection];

    self.resizeHandle = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 24, 24)];
    self.resizeHandle.backgroundColor = NCLRAccent();
    self.resizeHandle.layer.cornerRadius = 12.0;
    self.resizeHandle.hidden = YES;
    self.resizeHandle.userInteractionEnabled = YES;
    [self.resizeHandle addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self
                                                                                   action:@selector(resizeKey:)]];
    [self.preview addSubview:self.resizeHandle];

    [self refreshPreviewButtons];
    UIView *keyCard = [self card];
    self.keyEditTitle = [self label:@"选择画布上的按键"
                               size:13.0 weight:UIFontWeightSemibold
                              color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    UILabel *keySizeLabel = [self label:@"高度" size:12.0 weight:UIFontWeightSemibold
                                  color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    UILabel *keyWidthLabel = [self label:@"宽度" size:12.0 weight:UIFontWeightSemibold
                                   color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.keyWidthSlider = [[UISlider alloc] init];
    self.keyWidthSlider.minimumValue = 0.045f;
    self.keyWidthSlider.maximumValue = 1.0f;
    self.keyWidthSlider.value = 0.12f;
    [self.keyWidthSlider addTarget:self action:@selector(keySizeEditingStarted)
                  forControlEvents:UIControlEventTouchDown];
    [self.keyWidthSlider addTarget:self action:@selector(keySizeEditingFinished)
                  forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    self.keyWidthSlider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
    [self.keyWidthSlider addTarget:self action:@selector(keyWidthChanged:)
                  forControlEvents:UIControlEventValueChanged];
    self.keyWidthValue = [self label:@"0.12" size:11.0 weight:UIFontWeightSemibold
                             color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    self.keyWidthSlider.enabled = NO;
    self.keyWidthValue.textAlignment = NSTextAlignmentRight;
    [self.keyWidthValue.widthAnchor constraintEqualToConstant:48.0].active = YES;
    UIStackView *keyWidthRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[keyWidthLabel, self.keyWidthSlider, self.keyWidthValue]];
    keyWidthRow.axis = UILayoutConstraintAxisHorizontal;
    keyWidthRow.spacing = 10.0;
    keyWidthRow.alignment = UIStackViewAlignmentCenter;
    self.keySizeSlider = [[UISlider alloc] init];
    self.keySizeSlider.minimumValue = 0.045f;
    self.keySizeSlider.maximumValue = 0.45f;
    self.keySizeSlider.value = 0.12f;
    [self.keySizeSlider addTarget:self action:@selector(keySizeEditingStarted)
                  forControlEvents:UIControlEventTouchDown];
    [self.keySizeSlider addTarget:self action:@selector(keySizeEditingFinished)
                  forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    self.keySizeSlider.minimumTrackTintColor = NCLRColor(0.95, 0.95, 0.95, 1.0);
    [self.keySizeSlider addTarget:self action:@selector(keySizeChanged:)
                  forControlEvents:UIControlEventValueChanged];
    self.keySizeValue = [self label:@"0.12" size:11.0 weight:UIFontWeightSemibold
                             color:NCLRColor(0.95, 0.95, 0.95, 1.0)];
    self.keySizeSlider.enabled = NO;
    self.keySizeValue.textAlignment = NSTextAlignmentRight;
    [self.keySizeValue.widthAnchor constraintEqualToConstant:48.0].active = YES;
    UIStackView *keySizeRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[keySizeLabel, self.keySizeSlider, self.keySizeValue]];
    keySizeRow.axis = UILayoutConstraintAxisHorizontal;
    keySizeRow.spacing = 10.0;
    keySizeRow.alignment = UIStackViewAlignmentCenter;
    UILabel *keyVisibleLabel = [self label:@"显示" size:12.0 weight:UIFontWeightSemibold
                                    color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.keyVisibleSwitch = [[UISwitch alloc] init];
    self.keyVisibleSwitch.enabled = NO;
    self.keyVisibleSwitch.accessibilityLabel = @"在游戏中显示此按键";
    [self.keyVisibleSwitch addTarget:self action:@selector(keyVisibleChanged:)
                     forControlEvents:UIControlEventValueChanged];
    UIStackView *keyVisibleRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[keyVisibleLabel, self.keyVisibleSwitch]];
    keyVisibleRow.axis = UILayoutConstraintAxisHorizontal;
    keyVisibleRow.alignment = UIStackViewAlignmentCenter;
    keyVisibleRow.spacing = 6;
    self.triggerControl = [[UISegmentedControl alloc] initWithItems:@[@"点按", @"切换"]];
    self.triggerControl.accessibilityLabel = @"按键触发方式";
    self.triggerControl.enabled = NO;
    self.triggerControl.selectedSegmentIndex = 0;
    [self.triggerControl addTarget:self action:@selector(triggerChanged:) forControlEvents:UIControlEventValueChanged];
    UILabel *swipeThroughLabel = [self label:@"穿透滑屏" size:12.0 weight:UIFontWeightSemibold
                                         color:NCLRColor(0.94, 0.94, 0.94, 1.0)];
    self.swipeThroughSwitch = [[UISwitch alloc] init];
    self.swipeThroughSwitch.enabled = NO;
    self.swipeThroughSwitch.onTintColor = NCLRAccent();
    self.swipeThroughSwitch.accessibilityLabel = @"允许拖动穿过此按键转动视角";
    [self.swipeThroughSwitch addTarget:self action:@selector(swipeThroughChanged:)
                      forControlEvents:UIControlEventValueChanged];
    UIStackView *swipeThroughRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[swipeThroughLabel, [UIView new], self.swipeThroughSwitch]];
    swipeThroughRow.axis = UILayoutConstraintAxisHorizontal;
    swipeThroughRow.alignment = UIStackViewAlignmentCenter;
    swipeThroughRow.spacing = 8;
    UILabel *inspectorTitle = [self eyebrow:@"选中按键"];
    inspectorTitle.textColor = NCLRAccent();
    self.keyEditTitle.numberOfLines = 1;
    [self.keyEditTitle setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                      forAxis:UILayoutConstraintAxisHorizontal];
    self.deleteKeyButton = [self button:@"删除按键" action:@selector(deleteSelectedKey) primary:NO];
    self.deleteKeyButton.enabled = NO;
    [self.deleteKeyButton setTitleColor:NCLRDarkMode ? [UIColor colorWithRed:1 green:0.57 blue:0.57 alpha:1]
                                                   : [UIColor colorWithRed:0.62 green:0.12 blue:0.17 alpha:1]
                               forState:UIControlStateNormal];
    self.keyCoordinates = [self label:@"X —   Y —" size:12 weight:UIFontWeightMedium color:NCLRAccent()];
    self.keyCoordinates.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    NSMutableArray<UIView *> *inspector = [@[inspectorTitle, self.keyEditTitle, self.keyCoordinates] mutableCopy];
    for (NSString *axis in @[@"X", @"Y"]) {
        UISlider *slider = [[UISlider alloc] init];
        slider.minimumValue = 0.025;
        slider.maximumValue = 0.975;
        slider.enabled = NO;
        slider.accessibilityLabel = [axis stringByAppendingString:@" 坐标"];
        slider.minimumTrackTintColor = NCLRAccent();
        [slider addTarget:self action:@selector(keySizeEditingStarted) forControlEvents:UIControlEventTouchDown];
        [slider addTarget:self action:@selector(keySizeEditingFinished)
         forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [slider addTarget:self action:@selector(keyCoordinateChanged:) forControlEvents:UIControlEventValueChanged];
        if ([axis isEqualToString:@"X"]) self.keyXSlider = slider; else self.keyYSlider = slider;
        UILabel *axisLabel = [self label:axis size:12 weight:UIFontWeightSemibold color:NCLRAccent()];
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[axisLabel, slider]];
        row.alignment = UIStackViewAlignmentCenter;
        row.spacing = 10;
        [inspector addObject:row];
    }
    [inspector addObjectsFromArray:@[keyWidthRow, keySizeRow, keyVisibleRow,
                                      self.triggerControl, swipeThroughRow, self.deleteKeyButton]];
    UIStackView *keyStack = [[UIStackView alloc] initWithArrangedSubviews:inspector];
    keyStack.axis = UILayoutConstraintAxisVertical;
    keyStack.spacing = 9.0;
    keyStack.translatesAutoresizingMaskIntoConstraints = NO;
    [keyCard addSubview:keyStack];
    [NSLayoutConstraint activateConstraints:@[
        [keyStack.leadingAnchor constraintEqualToAnchor:keyCard.leadingAnchor constant:16.0],
        [keyStack.trailingAnchor constraintEqualToAnchor:keyCard.trailingAnchor constant:-16.0],
        [keyStack.topAnchor constraintEqualToAnchor:keyCard.topAnchor constant:14.0],
        [keyStack.bottomAnchor constraintEqualToAnchor:keyCard.bottomAnchor constant:-14.0],
    ]];
    self.editorInspector = keyCard;
    self.inspectorWidth = [keyCard.widthAnchor constraintEqualToConstant:222];
    self.editorWorkspace = [[UIStackView alloc] initWithArrangedSubviews:@[previewCard, keyCard]];
    self.editorWorkspace.axis = UILayoutConstraintAxisVertical;
    self.editorWorkspace.spacing = 12;
    [self.stack addArrangedSubview:self.editorWorkspace];
    UIButton *keyboardLayout = [self button:@"编辑系统键盘按钮位置"
                                     action:@selector(editKeyboardOverlay) primary:NO];
    [self.stack addArrangedSubview:keyboardLayout];
    [self.stack addArrangedSubview:[self gyroCard]];
    [self.stack addArrangedSubview:[self gamepadCard]];
    [self.stack addArrangedSubview:[self mouseCard]];
    [self.stack addArrangedSubview:[self hudCard]];
    [self.stack addArrangedSubview:menu];

    UIButton *save = [self button:@"保存" action:@selector(saveKeymap) primary:YES];
    UIButton *exit = [self button:@"退出" action:@selector(exitKeymap) primary:NO];
    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[save, exit]];
    actions.axis = UILayoutConstraintAxisHorizontal;
    actions.spacing = 10.0;
    actions.distribution = UIStackViewDistributionFillEqually;
    [self.stack addArrangedSubview:actions];
}

- (void)refreshPreviewButtons {
    NSMutableArray<NSString *> *canvasKeys = [NCLRKeymap.shared.bindings.allKeys mutableCopy];
    for (NSDictionary *item in NCLRKeymap.shared.menuKeys) {
        NSString *identifier = item[@"id"];
        if (identifier.length > 0) [canvasKeys addObject:identifier];
    }
    for (NSString *key in canvasKeys) {
        if (self.previewButtons[key] || [key isEqualToString:@"forward"] || [key isEqualToString:@"back"] ||
            [key isEqualToString:@"left"] || [key isEqualToString:@"right"]) {
            continue;
        }
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.accessibilityIdentifier = key;
        BOOL move = [key isEqualToString:@"move"];
        if (move) {
            [button setTitle:nil forState:UIControlStateNormal];
            button.backgroundColor = NCLRSurface();
            UIView *knob = [[UIView alloc] initWithFrame:CGRectZero];
            knob.tag = 991;
            knob.userInteractionEnabled = NO;
            knob.backgroundColor = NCLRAccent();
            knob.layer.cornerRadius = 8.0;
            [button addSubview:knob];
            UILabel *caption = [self label:@"移动" size:9.0 weight:UIFontWeightSemibold
                                         color:NCLRColor(0.92, 0.92, 0.92, 1.0)];
            caption.tag = 992;
            caption.textAlignment = NSTextAlignmentCenter;
            caption.userInteractionEnabled = NO;
            caption.translatesAutoresizingMaskIntoConstraints = YES;
            [button addSubview:caption];
        } else {
            NSString *binding = [NCLRKeymap.shared labelForCanvasKey:key];
            button.accessibilityLabel = binding;
            NSString *caption = [binding isEqualToString:@"MouseLeft"] ? @"左键"
                : [binding isEqualToString:@"MouseRight"] ? @"右键"
                : [binding isEqualToString:@"MouseMiddle"] ? @"中键"
                : [binding isEqualToString:@"Space"] ? @"空格" : binding;
            [button setTitle:caption forState:UIControlStateNormal];
            [button setTitleColor:NCLRColor(0.04, 0.04, 0.04, 1.0) forState:UIControlStateNormal];
            button.titleLabel.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightBold];
            button.backgroundColor = NCLRColor(0.95, 0.95, 0.95, 0.86);
            button.layer.cornerRadius = 8.0;
        }
        [button addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self
                                                                            action:@selector(dragKey:)]];
        [button addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self
                                                                              action:@selector(tapKey:)]];
        [self.preview addSubview:button];
        self.previewButtons[key] = button;
    }
    [self.preview bringSubviewToFront:self.selection];
    [self.preview bringSubviewToFront:self.resizeHandle];
    [self.preview setNeedsLayout];
}

- (UIView *)gyroCard {
    UIView *card = [self card];
    UILabel *title = [self label:@"陀螺仪视角" size:15 weight:UIFontWeightSemibold
                            color:NCLRColor(0.94, 0.94, 0.94, 1)];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"gyroscope"]];
    icon.tintColor = NCLRAccent();
    icon.contentMode = UIViewContentModeScaleAspectFit;
    self.gyroSourceControl = [[UISegmentedControl alloc]
        initWithItems:@[@"关闭", @"设备", @"DualSense"]];
    self.gyroSourceControl.selectedSegmentIndex = NCLRKeymap.shared.gyroSource;
    self.gyroSourceControl.accessibilityLabel = @"陀螺仪来源";
    [self.gyroSourceControl addTarget:self action:@selector(gyroSourceChanged:)
                     forControlEvents:UIControlEventValueChanged];
    UIView *spacer = [UIView new];
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:
        @[icon, title, spacer, self.gyroSourceControl]];
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 10;
    BOOL gyroOn = NCLRKeymap.shared.gyroSource != 0;
    self.gyroSlider = [[UISlider alloc] init];
    self.gyroSlider.minimumValue = 0.25;
    self.gyroSlider.maximumValue = 2.5;
    self.gyroSlider.value = NCLRKeymap.shared.gyroSensitivity;
    self.gyroSlider.enabled = gyroOn;
    self.gyroSlider.minimumTrackTintColor = NCLRAccent();
    self.gyroSlider.accessibilityLabel = @"陀螺仪灵敏度";
    [self.gyroSlider addTarget:self action:@selector(gyroSensitivityChanged:) forControlEvents:UIControlEventValueChanged];
    UILabel *caption = [self label:@"灵敏度" size:12 weight:UIFontWeightMedium color:NCLRColor(0.76,0.76,0.76,1)];
    self.gyroValue = [self label:[NSString stringWithFormat:@"%.2f×", self.gyroSlider.value]
                           size:12 weight:UIFontWeightSemibold color:NCLRAccent()];
    self.gyroValue.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[caption, self.gyroSlider, self.gyroValue]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10;
    self.gyroDeadzoneSlider = [[UISlider alloc] init];
    self.gyroDeadzoneSlider.minimumValue = 0.0;
    self.gyroDeadzoneSlider.maximumValue = 0.05;
    self.gyroDeadzoneSlider.value = NCLRKeymap.shared.gyroDeadzone;
    self.gyroDeadzoneSlider.enabled = gyroOn;
    self.gyroDeadzoneSlider.minimumTrackTintColor = NCLRAccent();
    self.gyroDeadzoneSlider.accessibilityLabel = @"陀螺仪死区";
    [self.gyroDeadzoneSlider addTarget:self action:@selector(gyroDeadzoneChanged:)
                      forControlEvents:UIControlEventValueChanged];
    UILabel *deadzoneCaption = [self label:@"死区" size:12 weight:UIFontWeightMedium
                                     color:NCLRColor(0.76, 0.76, 0.76, 1)];
    self.gyroDeadzoneValue = [self label:[NSString stringWithFormat:@"%.3f", self.gyroDeadzoneSlider.value]
                                    size:12 weight:UIFontWeightSemibold color:NCLRAccent()];
    self.gyroDeadzoneValue.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    UIStackView *deadzoneRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[deadzoneCaption, self.gyroDeadzoneSlider, self.gyroDeadzoneValue]];
    deadzoneRow.alignment = UIStackViewAlignmentCenter;
    deadzoneRow.spacing = 10;
    self.gyroInvertXSwitch = [self gyroAxisSwitch:NCLRKeymap.shared.gyroInvertX
                                          label:@"反转 X 轴（左右）" enabled:gyroOn];
    self.gyroInvertYSwitch = [self gyroAxisSwitch:NCLRKeymap.shared.gyroInvertY
                                          label:@"反转 Y 轴（上下）" enabled:gyroOn];
    UIStackView *invertXRow = [self gyroAxisRow:self.gyroInvertXSwitch];
    UIStackView *invertYRow = [self gyroAxisRow:self.gyroInvertYSwitch];
    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:
        @[header, row, deadzoneRow, invertXRow, invertYRow]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 5;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [icon.widthAnchor constraintEqualToConstant:22],
        [icon.heightAnchor constraintEqualToConstant:22],
        [self.gyroValue.widthAnchor constraintEqualToConstant:42],
        [self.gyroDeadzoneValue.widthAnchor constraintEqualToConstant:42],
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:10],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10],
    ]];
    CMMotionManager *motion = [CMMotionManager new];
    if (!motion.gyroAvailable) {
        [self.gyroSourceControl setEnabled:NO forSegmentAtIndex:1];
        if (NCLRKeymap.shared.gyroSource == 1) {
            self.gyroSourceControl.selectedSegmentIndex = 0;
            NCLRKeymap.shared.gyroSource = 0;
            [self applyGyroSourceState];
        }
    }
    return card;
}

- (UISwitch *)gyroAxisSwitch:(BOOL)on label:(NSString *)label enabled:(BOOL)enabled {
    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = on;
    toggle.enabled = enabled;
    toggle.onTintColor = NCLRAccent();
    toggle.accessibilityLabel = label;
    [toggle addTarget:self action:@selector(gyroAxesChanged) forControlEvents:UIControlEventValueChanged];
    return toggle;
}

- (UIStackView *)gyroAxisRow:(UISwitch *)toggle {
    UILabel *label = [self label:toggle.accessibilityLabel size:12 weight:UIFontWeightMedium
                            color:NCLRColor(0.76, 0.76, 0.76, 1)];
    label.isAccessibilityElement = NO;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, [UIView new], toggle]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10;
    return row;
}

- (void)gyroAxesChanged {
    NCLRKeymap *keymap = NCLRKeymap.shared;
    keymap.gyroInvertX = self.gyroInvertXSwitch.on;
    keymap.gyroInvertY = self.gyroInvertYSwitch.on;
    [keymap save];
}

// DualSense 手柄卡片：开关、细腻震动与摇杆参数。震动走 CoreHaptics（触感
// 引擎），DualSense 的马达能还原完整的强度与锐度包络。
- (UIView *)gamepadCard {
    UIView *card = [self card];
    NCLRKeymap *keymap = NCLRKeymap.shared;
    UILabel *title = [self label:@"DualSense 手柄" size:15 weight:UIFontWeightSemibold
                            color:NCLRColor(0.94, 0.94, 0.94, 1)];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"gamecontroller.fill"]];
    icon.tintColor = NCLRAccent();
    icon.contentMode = UIViewContentModeScaleAspectFit;
    self.gamepadEnabledSwitch = [[UISwitch alloc] init];
    self.gamepadEnabledSwitch.on = keymap.gamepadEnabled;
    self.gamepadEnabledSwitch.onTintColor = NCLRAccent();
    self.gamepadEnabledSwitch.accessibilityLabel = @"启用手柄输入";
    [self.gamepadEnabledSwitch addTarget:self action:@selector(gamepadEnabledChanged:)
                        forControlEvents:UIControlEventValueChanged];
    UIView *spacer = [UIView new];
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:
        @[icon, title, spacer, self.gamepadEnabledSwitch]];
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 10;

    UILabel *hapticTitle = [self label:@"细腻震动" size:12 weight:UIFontWeightSemibold
                                  color:NCLRColor(0.86, 0.86, 0.86, 1)];
    self.hapticEnabledSwitch = [[UISwitch alloc] init];
    self.hapticEnabledSwitch.on = keymap.hapticEnabled;
    self.hapticEnabledSwitch.onTintColor = NCLRAccent();
    self.hapticEnabledSwitch.accessibilityLabel = @"启用手柄震动";
    [self.hapticEnabledSwitch addTarget:self action:@selector(hapticEnabledChanged:)
                       forControlEvents:UIControlEventValueChanged];
    self.hapticTestButton = [self button:@"试一下" action:@selector(hapticTestTapped) primary:NO];
    UIStackView *hapticHeader = [[UIStackView alloc] initWithArrangedSubviews:
        @[hapticTitle, [UIView new], self.hapticTestButton, self.hapticEnabledSwitch]];
    hapticHeader.alignment = UIStackViewAlignmentCenter;
    hapticHeader.spacing = 10;

    self.hapticIntensitySlider = [self sliderWithMin:0.0 max:1.5 value:keymap.hapticIntensity
                                            label:@"震动强度"];
    [self.hapticIntensitySlider addTarget:self action:@selector(hapticIntensityChanged:)
                         forControlEvents:UIControlEventValueChanged];
    self.hapticIntensityValue = [self valueLabelForSlider:self.hapticIntensitySlider digits:2 suffix:@""];
    self.hapticSharpnessSlider = [self sliderWithMin:0.0 max:1.0 value:keymap.hapticSharpness
                                              label:@"细腻度"];
    [self.hapticSharpnessSlider addTarget:self action:@selector(hapticSharpnessChanged:)
                         forControlEvents:UIControlEventValueChanged];
    self.hapticSharpnessValue = [self valueLabelForSlider:self.hapticSharpnessSlider digits:2 suffix:@""];
    UILabel *hapticHint = [self label:@"强度控制总体力道，细腻度越高触感越清脆锐利，越低越圆润绵长。"
                                 size:11 weight:UIFontWeightRegular
                                color:NCLRColor(0.66, 0.66, 0.66, 1)];
    hapticHint.numberOfLines = 0;

    UILabel *stickTitle = [self label:@"摇杆" size:12 weight:UIFontWeightSemibold
                                 color:NCLRColor(0.86, 0.86, 0.86, 1)];
    self.stickDeadzoneSlider = [self sliderWithMin:0.0 max:0.5 value:keymap.stickDeadzone
                                             label:@"死区"];
    [self.stickDeadzoneSlider addTarget:self action:@selector(stickDeadzoneChanged:)
                       forControlEvents:UIControlEventValueChanged];
    self.stickDeadzoneValue = [self valueLabelForSlider:self.stickDeadzoneSlider digits:2 suffix:@""];
    self.stickSensitivitySlider = [self sliderWithMin:0.25 max:3.0 value:keymap.stickSensitivity
                                                label:@"灵敏度"];
    [self.stickSensitivitySlider addTarget:self action:@selector(stickSensitivityChanged:)
                          forControlEvents:UIControlEventValueChanged];
    self.stickSensitivityValue = [self valueLabelForSlider:self.stickSensitivitySlider digits:2 suffix:@"×"];
    self.stickCurveSlider = [self sliderWithMin:0.0 max:1.0 value:keymap.stickCurve
                                          label:@"响应曲线"];
    [self.stickCurveSlider addTarget:self action:@selector(stickCurveChanged:)
                    forControlEvents:UIControlEventValueChanged];
    self.stickCurveValue = [self valueLabelForSlider:self.stickCurveSlider digits:2 suffix:@""];
    UILabel *stickHint = [self label:@"曲线 0 为线性，越大起步越柔、推满越急。"
                                size:11 weight:UIFontWeightRegular
                               color:NCLRColor(0.66, 0.66, 0.66, 1)];
    stickHint.numberOfLines = 0;

    UIStackView *intensityRow = [self sliderRow:@"强度"
                                        slider:self.hapticIntensitySlider
                                          value:self.hapticIntensityValue];
    UIStackView *sharpnessRow = [self sliderRow:@"细腻度"
                                         slider:self.hapticSharpnessSlider
                                           value:self.hapticSharpnessValue];
    UIStackView *deadzoneRow = [self sliderRow:@"死区"
                                        slider:self.stickDeadzoneSlider
                                          value:self.stickDeadzoneValue];
    UIStackView *sensitivityRow = [self sliderRow:@"灵敏度"
                                           slider:self.stickSensitivitySlider
                                             value:self.stickSensitivityValue];
    UIStackView *curveRow = [self sliderRow:@"响应曲线"
                                     slider:self.stickCurveSlider
                                       value:self.stickCurveValue];
    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:
        @[header, hapticHeader, intensityRow, sharpnessRow, hapticHint,
          stickTitle, deadzoneRow, sensitivityRow, curveRow, stickHint]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 6;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [icon.widthAnchor constraintEqualToConstant:22],
        [icon.heightAnchor constraintEqualToConstant:22],
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:10],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10],
    ]];
    return card;
}

// 触控 HUD 总开关：一个选项卡关掉所有屏幕上的手柄 HUD（内置触控键与
// Bedrock 触控模组），接 DualSense 后整块屏幕都留给画面。
- (UIView *)hudCard {
    UIView *card = [self card];
    NCLRKeymap *keymap = NCLRKeymap.shared;
    UILabel *title = [self label:@"手柄 HUD 显示" size:15 weight:UIFontWeightSemibold
                            color:NCLRColor(0.94, 0.94, 0.94, 1)];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"rectangle.slash"]];
    icon.tintColor = NCLRAccent();
    icon.contentMode = UIViewContentModeScaleAspectFit;
    self.hudHiddenSwitch = [[UISwitch alloc] init];
    self.hudHiddenSwitch.on = keymap.hudHidden;
    self.hudHiddenSwitch.onTintColor = NCLRAccent();
    self.hudHiddenSwitch.accessibilityLabel = @"关闭全部触控 HUD";
    [self.hudHiddenSwitch addTarget:self action:@selector(hudHiddenChanged:)
                   forControlEvents:UIControlEventValueChanged];
    UIView *spacer = [UIView new];
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:
        @[icon, title, spacer, self.hudHiddenSwitch]];
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 10;
    UILabel *hint = [self label:@"开启后隐藏全部屏幕上的触控按键与 Bedrock 触控模组 HUD；接入键鼠或 DualSense 时也会自动隐藏内置触控键。模组开关下次启动生效。"
                            size:11 weight:UIFontWeightRegular
                           color:NCLRColor(0.66, 0.66, 0.66, 1)];
    hint.numberOfLines = 0;
    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[header, hint]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 6;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [icon.widthAnchor constraintEqualToConstant:22],
        [icon.heightAnchor constraintEqualToConstant:22],
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:10],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10],
    ]];
    return card;
}

- (UISlider *)sliderWithMin:(float)min max:(float)max value:(float)value label:(NSString *)label {
    UISlider *slider = [[UISlider alloc] init];
    slider.minimumValue = min;
    slider.maximumValue = max;
    slider.value = value;
    slider.minimumTrackTintColor = NCLRAccent();
    slider.accessibilityLabel = label;
    return slider;
}

- (UILabel *)valueLabelForSlider:(UISlider *)slider digits:(NSInteger)digits suffix:(NSString *)suffix {
    UILabel *label = [self label:[NSString stringWithFormat:@"%.*f%@", (int)digits, slider.value, suffix]
                            size:12 weight:UIFontWeightSemibold color:NCLRAccent()];
    label.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    return label;
}

- (UIStackView *)sliderRow:(NSString *)caption slider:(UISlider *)slider value:(UILabel *)value {
    UILabel *label = [self label:caption size:12 weight:UIFontWeightMedium
                            color:NCLRColor(0.76, 0.76, 0.76, 1)];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, slider, value]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10;
    [value.widthAnchor constraintEqualToConstant:46].active = YES;
    [label.widthAnchor constraintEqualToConstant:64].active = YES;
    return row;
}

- (void)gamepadEnabledChanged:(UISwitch *)sender {
    NCLRKeymap.shared.gamepadEnabled = sender.on;
    [NCLRKeymap.shared save];
}

- (void)hapticEnabledChanged:(UISwitch *)sender {
    NCLRKeymap.shared.hapticEnabled = sender.on;
    [NCLRKeymap.shared save];
}

- (void)hapticIntensityChanged:(UISlider *)sender {
    self.hapticIntensityValue.text = [NSString stringWithFormat:@"%.2f", sender.value];
    NCLRKeymap.shared.hapticIntensity = sender.value;
    [NCLRKeymap.shared save];
}

- (void)hapticSharpnessChanged:(UISlider *)sender {
    self.hapticSharpnessValue.text = [NSString stringWithFormat:@"%.2f", sender.value];
    NCLRKeymap.shared.hapticSharpness = sender.value;
    [NCLRKeymap.shared save];
}

- (void)stickDeadzoneChanged:(UISlider *)sender {
    self.stickDeadzoneValue.text = [NSString stringWithFormat:@"%.2f", sender.value];
    NCLRKeymap.shared.stickDeadzone = sender.value;
    [NCLRKeymap.shared save];
}

- (void)stickSensitivityChanged:(UISlider *)sender {
    self.stickSensitivityValue.text = [NSString stringWithFormat:@"%.2f×", sender.value];
    NCLRKeymap.shared.stickSensitivity = sender.value;
    [NCLRKeymap.shared save];
}

- (void)stickCurveChanged:(UISlider *)sender {
    self.stickCurveValue.text = [NSString stringWithFormat:@"%.2f", sender.value];
    NCLRKeymap.shared.stickCurve = sender.value;
    [NCLRKeymap.shared save];
}

// 试震：按当前强度与细腻度播放一次「受伤」和一次「方块破坏」。
- (void)hapticTestTapped {
    [NCLRGamepad.shared refreshForTest];
    [NCLRGamepad.shared playHapticKind:1 strong:0.8 weak:0.6 millis:300 extra:2.0];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [NCLRGamepad.shared playHapticKind:2 strong:0.6 weak:0.6 millis:120 extra:0];
    });
}

- (void)hudHiddenChanged:(UISwitch *)sender {
    NCLRKeymap *keymap = NCLRKeymap.shared;
    keymap.hudHidden = sender.on;
    NCLRHudHidden = sender.on;
    [keymap save];
    // The built-in touchpad hides through the hardware-input hint; the
    // Bedrock touch mod hides by switching it off for the next launch.
    NCLRWriteModSwitch(@"touch_controller", !sender.on, sender.on ? NO : YES);
    [NCLRHardwareInput.shared refreshDevices];
}

- (UIView *)mouseCard {
    UIView *card = [self card];
    UILabel *title = [self label:@"外接鼠标" size:15 weight:UIFontWeightSemibold
                            color:NCLRColor(0.94, 0.94, 0.94, 1)];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"computermouse"]];
    icon.tintColor = NCLRAccent();
    icon.contentMode = UIViewContentModeScaleAspectFit;
    UIView *spacer = [UIView new];
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[icon, title, spacer]];
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 10;
    UILabel *hint = [self label:@"键鼠接入时触控键自动隐藏。视角方向不合适时在这里校正，设置会保存。"
                            size:11 weight:UIFontWeightRegular
                           color:NCLRColor(0.66, 0.66, 0.66, 1)];
    hint.numberOfLines = 0;
    self.mouseSensitivitySlider = [[UISlider alloc] init];
    self.mouseSensitivitySlider.minimumValue = 0.5;
    self.mouseSensitivitySlider.maximumValue = 5.0;
    self.mouseSensitivitySlider.value = NCLRKeymap.shared.mouseSensitivity;
    self.mouseSensitivitySlider.minimumTrackTintColor = NCLRAccent();
    self.mouseSensitivitySlider.accessibilityLabel = @"鼠标灵敏度";
    [self.mouseSensitivitySlider addTarget:self
                                    action:@selector(mouseSensitivityChanged:)
                          forControlEvents:UIControlEventValueChanged];
    UILabel *sensCaption = [self label:@"灵敏度" size:12 weight:UIFontWeightMedium
                                color:NCLRColor(0.76, 0.76, 0.76, 1)];
    self.mouseSensitivityValue = [self label:[NSString stringWithFormat:@"%.2f×", self.mouseSensitivitySlider.value]
                                        size:12 weight:UIFontWeightSemibold color:NCLRAccent()];
    self.mouseSensitivityValue.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    UIStackView *sensRow = [[UIStackView alloc] initWithArrangedSubviews:
        @[sensCaption, self.mouseSensitivitySlider, self.mouseSensitivityValue]];
    sensRow.alignment = UIStackViewAlignmentCenter;
    sensRow.spacing = 10;
    self.mouseInvertXSwitch = [self mouseAxisSwitch:NCLRKeymap.shared.mouseInvertX
                                             label:@"反转 X 轴（左右）"];
    self.mouseInvertYSwitch = [self mouseAxisSwitch:NCLRKeymap.shared.mouseInvertY
                                             label:@"反转 Y 轴（上下）"];
    self.mouseSwapAxesSwitch = [self mouseAxisSwitch:NCLRKeymap.shared.mouseSwapAxes
                                              label:@"交换 X / Y 轴"];
    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[
        header,
        hint,
        sensRow,
        [self mouseAxisRow:self.mouseInvertXSwitch],
        [self mouseAxisRow:self.mouseInvertYSwitch],
        [self mouseAxisRow:self.mouseSwapAxesSwitch],
    ]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 5;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [icon.widthAnchor constraintEqualToConstant:22],
        [icon.heightAnchor constraintEqualToConstant:22],
        [self.mouseSensitivityValue.widthAnchor constraintEqualToConstant:46],
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:10],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10],
    ]];
    return card;
}

- (UISwitch *)mouseAxisSwitch:(BOOL)on label:(NSString *)label {
    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = on;
    toggle.onTintColor = NCLRAccent();
    toggle.accessibilityLabel = label;
    [toggle addTarget:self action:@selector(mouseAxesChanged) forControlEvents:UIControlEventValueChanged];
    return toggle;
}

- (UIStackView *)mouseAxisRow:(UISwitch *)toggle {
    UILabel *label = [self label:toggle.accessibilityLabel size:12 weight:UIFontWeightMedium
                            color:NCLRColor(0.76, 0.76, 0.76, 1)];
    label.isAccessibilityElement = NO;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, [UIView new], toggle]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10;
    return row;
}

- (void)mouseAxesChanged {
    NCLRKeymap *keymap = NCLRKeymap.shared;
    keymap.mouseInvertX = self.mouseInvertXSwitch.on;
    keymap.mouseInvertY = self.mouseInvertYSwitch.on;
    keymap.mouseSwapAxes = self.mouseSwapAxesSwitch.on;
    NCLRMouseInvertX = keymap.mouseInvertX;
    NCLRMouseInvertY = keymap.mouseInvertY;
    NCLRMouseSwapAxes = keymap.mouseSwapAxes;
    NCLRMouseSensitivity = keymap.mouseSensitivity;
    [keymap save];
}

- (void)mouseSensitivityChanged:(UISlider *)sender {
    self.mouseSensitivityValue.text = [NSString stringWithFormat:@"%.2f×", sender.value];
    NCLRKeymap.shared.mouseSensitivity = sender.value;
    NCLRMouseSensitivity = sender.value;
    [NCLRKeymap.shared save];
}

- (void)gyroToggled:(UISwitch *)sender {
    NCLRKeymap.shared.gyroEnabled = sender.on;
    self.gyroSlider.enabled = sender.on;
    self.gyroInvertXSwitch.enabled = sender.on;
    self.gyroInvertYSwitch.enabled = sender.on;
    [NCLRKeymap.shared save];
}

- (void)applyGyroSourceState {
    BOOL on = NCLRKeymap.shared.gyroSource != 0;
    self.gyroSlider.enabled = on;
    self.gyroDeadzoneSlider.enabled = on;
    self.gyroInvertXSwitch.enabled = on;
    self.gyroInvertYSwitch.enabled = on;
}

- (void)gyroSourceChanged:(UISegmentedControl *)sender {
    NCLRKeymap *keymap = NCLRKeymap.shared;
    keymap.gyroSource = sender.selectedSegmentIndex;
    keymap.gyroEnabled = keymap.gyroSource != 0;
    [self applyGyroSourceState];
    [keymap save];
}

- (void)gyroDeadzoneChanged:(UISlider *)sender {
    self.gyroDeadzoneValue.text = [NSString stringWithFormat:@"%.3f", sender.value];
    NCLRKeymap.shared.gyroDeadzone = sender.value;
    NCLRGyroDeadzone = sender.value;
    [NCLRKeymap.shared save];
}

- (void)gyroSensitivityChanged:(UISlider *)sender {
    self.gyroValue.text = [NSString stringWithFormat:@"%.2f×", sender.value];
    NCLRKeymap.shared.gyroSensitivity = sender.value;
    [NCLRKeymap.shared save];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    BOOL wide = !self.canvasFullscreen && CGRectGetWidth(self.view.bounds) >= 720;
    UILayoutConstraintAxis axis = wide ? UILayoutConstraintAxisHorizontal : UILayoutConstraintAxisVertical;
    if (self.editorWorkspace.axis != axis) {
        self.inspectorWidth.active = NO;
        self.editorWorkspace.axis = axis;
        self.inspectorWidth.active = wide;
    }
}

- (UIButton *)canvasTool:(NSString *)symbol label:(NSString *)label action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.tintColor = NCLRColor(0.94, 0.94, 0.94, 1.0);
    button.accessibilityLabel = label;
    [button setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    [NSLayoutConstraint activateConstraints:@[
        [button.widthAnchor constraintEqualToConstant:44],
        [button.heightAnchor constraintEqualToConstant:44],
    ]];
    if (action) [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)updateCanvasTools {
    self.undoTool.enabled = self.undoStack.count > 0;
    self.redoTool.enabled = self.redoStack.count > 0;
    self.gridTool.tintColor = self.grid.hidden ? NCLRColor(0.94, 0.94, 0.94, 1.0) : NCLRAccent();
    self.gridTool.accessibilityValue = self.grid.hidden ? @"已隐藏" : @"已显示";
}

- (void)toggleMenu {
    self.touchSettings.hidden = !self.touchSettings.hidden;
    [self.menuToggle setTitle:(self.touchSettings.hidden ? @"触控设置  ▾" : @"触控设置  ▴")
                     forState:UIControlStateNormal];
}

- (void)sizePresetChanged:(UISegmentedControl *)control {
    CGFloat sizes[3] = {0.85, 1.0, 1.15};
    self.sizeSlider.value = sizes[control.selectedSegmentIndex];
    [self sizeChanged:self.sizeSlider];
}

- (void)sizeChanged:(UISlider *)slider {
    self.sizeValue.text = [NSString stringWithFormat:@"%.2fx", slider.value];
    NCLRKeymap.shared.buttonSize = slider.value;
    for (UIButton *button in self.keyButtons) {
        button.titleLabel.font = [UIFont monospacedSystemFontOfSize:14.0 * slider.value
                                                              weight:UIFontWeightSemibold];
    }
    [self.preview setNeedsLayout];
}

- (BOOL)showsKeyOnCanvas:(NSString *)key {
    NSInteger screen = self.layoutScreenControl.selectedSegmentIndex;
    if (screen == 1 || screen == 2) {
        NSString *screenName = screen == 1 ? @"inventory" : @"pause";
        for (NSDictionary *item in NCLRKeymap.shared.menuKeys) {
            if ([item[@"id"] isEqual:key] && [item[@"screen"] isEqual:screenName]) return YES;
        }
        if (screen == 1) {
            return [key isEqualToString:NCLRInventoryEscape] ||
                   [key isEqualToString:NCLRInventoryKeyboard];
        }
        return [key isEqualToString:NCLRPauseEscape] ||
               [key isEqualToString:NCLRPauseKeyboard];
    }
    return !NCLRIsMenuKey(key) && ![NCLRKeymap.shared isMenuCanvasKey:key];
}

- (void)layoutScreenChanged {
    NSInteger screen = self.layoutScreenControl.selectedSegmentIndex;
    NSString *key = screen == 1 ? NCLRInventoryEscape : screen == 2 ? NCLRPauseEscape : nil;
    [self selectKey:key];
}

- (void)updateCoordinateReadout {
    NSDictionary *position = self.selectedKey ? NCLRKeymap.shared.positions[self.selectedKey] : nil;
    self.keyXSlider.enabled = position != nil;
    self.keyYSlider.enabled = position != nil;
    if (!position) {
        self.keyCoordinates.text = @"X —   Y —";
        return;
    }
    self.keyXSlider.value = [position[@"x"] doubleValue];
    self.keyYSlider.value = [position[@"y"] doubleValue];
    self.keyCoordinates.text = [NSString stringWithFormat:@"X %.1f%%   Y %.1f%%",
        100 * [position[@"x"] doubleValue], 100 * [position[@"y"] doubleValue]];
}

- (void)keyCoordinateChanged:(UISlider *)sender {
    if (!self.selectedKey.length) return;
    NSMutableDictionary *position = [NCLRKeymap.shared.positions[self.selectedKey] mutableCopy];
    if (!position) return;
    NSDictionary *before = sender.isTracking ? nil : [self keyLayoutSnapshot];
    position[sender == self.keyXSlider ? @"x" : @"y"] = @(sender.value);
    NCLRKeymap.shared.positions[self.selectedKey] = position;
    if (before) {
        [self pushUndo:before];
        [NCLRKeymap.shared save];
    }
    [self updateCoordinateReadout];
    [self.preview setNeedsLayout];
}

- (void)layoutPreviewKeys {
    if (self.preview.bounds.size.width <= 0.0 || self.preview.bounds.size.height <= 0.0) {
        return;
    }
    self.grid.frame = self.preview.bounds;
    for (NSString *key in self.previewButtons) {
        UIButton *button = self.previewButtons[key];
        // A menu key added here lives in `menuKeys`, not `bindings`; requiring a
        // binding hid it from the editor while the game still drew it on the
        // pause/inventory screen.
        BOOL exists = NCLRKeymap.shared.bindings[key] != nil ||
            [NCLRKeymap.shared isMenuCanvasKey:key];
        button.hidden = ![self showsKeyOnCanvas:key] ||
            [NCLRKeymap.shared.deletedKeys containsObject:key] || !exists;
        if (button.hidden) continue;
        NSDictionary *position = key.length ? NCLRKeymap.shared.positions[key] : nil;
        if (position == nil) position = @{ @"x" : @0.5, @"y" : @0.5, @"size" : @0.08, @"width" : @0.08 };
        CGFloat x = [position[@"x"] doubleValue];
        CGFloat y = [position[@"y"] doubleValue];
        CGRect area = [self previewContentRect];
        BOOL menuKey = NCLRIsMenuKey(key);
        CGFloat scale = menuKey ? 1.0 : NCLRKeymap.shared.buttonSize;
        CGFloat size = [position[@"size"] doubleValue] * area.size.height * scale;
        CGFloat width = NCLRKeyWidthForPosition(position, key) * area.size.height * scale;
        size = MIN(area.size.height, MAX(menuKey ? 1.0 : 26.0, size));
        width = MIN(area.size.width, MAX(menuKey ? 1.0 : 26.0, width));
        CGFloat centerX = area.origin.x + x * area.size.width;
        CGFloat centerY = area.origin.y + y * area.size.height;
        centerX = MAX(CGRectGetMinX(area) + width / 2.0,
                      MIN(CGRectGetMaxX(area) - width / 2.0, centerX));
        centerY = MAX(CGRectGetMinY(area) + size / 2.0,
                      MIN(CGRectGetMaxY(area) - size / 2.0, centerY));
        button.frame = CGRectMake(centerX - width / 2.0, centerY - size / 2.0, width, size);
        button.titleLabel.font = [UIFont monospacedSystemFontOfSize:MAX(9.0, 11.0 * NCLRKeymap.shared.buttonSize)
                                                              weight:UIFontWeightBold];
        BOOL move = [key isEqualToString:@"move"];
        BOOL hidden = [NCLRKeymap.shared isHidden:key];
        button.alpha = 1.0;
        UIColor *keyInk = hidden || move ? NCLRColor(0.95, 0.95, 0.95, 1.0)
            : NCLRDarkMode ? UIColor.blackColor : UIColor.whiteColor;
        button.backgroundColor = hidden || move ? NCLRSurface() : NCLRAccent();
        [button setTitleColor:keyInk forState:UIControlStateNormal];
        button.titleLabel.adjustsFontSizeToFitWidth = YES;
        button.titleLabel.minimumScaleFactor = 0.65;
        button.accessibilityValue = hidden ? @"游戏中隐藏" : @"游戏中显示";
        button.layer.cornerRadius = move ? size / 2.0 : 8.0;
        UIView *knob = [button viewWithTag:991];
        UILabel *caption = (UILabel *)[button viewWithTag:992];
        if (move) {
            CGFloat knobSize = MAX(18.0, size * 0.42);
            knob.frame = CGRectMake((size - knobSize) / 2.0, (size - knobSize) / 2.0 - 4.0, knobSize, knobSize);
            knob.layer.cornerRadius = knobSize / 2.0;
            caption.frame = CGRectMake(0.0, size - 18.0, size, 14.0);
        }
    }
    [self updateSelection];
}

- (void)selectKey:(NSString *)key {
    BOOL menuCanvasKey = [NCLRKeymap.shared isMenuCanvasKey:key];
    if (key && ([NCLRKeymap.shared.deletedKeys containsObject:key] ||
                (!NCLRKeymap.shared.bindings[key] && !menuCanvasKey))) key = nil;
    self.selectedKey = key;
    self.deleteKeyButton.enabled = key.length > 0 && (!NCLRIsMenuKey(key));
    self.triggerControl.enabled = key.length > 0 && !NCLRIsMenuKey(key) && !menuCanvasKey && ![key isEqualToString:@"move"];
    self.triggerControl.selectedSegmentIndex = key.length > 0 &&
        [NCLRKeymap.shared.triggerModes[key] isEqualToString:@"toggle"] ? 1 : 0;
    self.swipeThroughSwitch.enabled = key.length > 0 && !NCLRIsMenuKey(key) &&
        !menuCanvasKey && ![key isEqualToString:@"move"] &&
        ![key isEqualToString:@"keyboard"];
    self.swipeThroughSwitch.on = key.length > 0 &&
        [NCLRKeymap.shared.swipeThroughKeys containsObject:key];
    self.keySizeSlider.enabled = key.length > 0;
    self.keyVisibleSwitch.enabled = key.length > 0 && !NCLRIsMenuKey(key) && !menuCanvasKey;
    NSDictionary *position = key.length ? NCLRKeymap.shared.positions[key] : nil;
    CGFloat size = [position[@"size"] doubleValue];
    if (size <= 0.0) size = 0.12;
    CGFloat width = position ? NCLRKeyWidthForPosition(position, key) : 0.12;
    self.keySizeSlider.value = size;
    self.keySizeValue.text = [NSString stringWithFormat:@"%.2f", size];
    self.keyWidthSlider.value = width;
    self.keyWidthValue.text = [NSString stringWithFormat:@"%.2f", width];
    self.keyWidthSlider.enabled = key.length > 0;
    self.keyVisibleSwitch.on = key.length > 0 && ![NCLRKeymap.shared isHidden:key];
    NSString *caption = key.length ? [self.previewButtons[key] titleForState:UIControlStateNormal] : nil;
    self.keyEditTitle.text = key.length > 0 ? (caption ?: @"移动摇杆") : @"选择画布上的按键";
    self.canvasStatus.text = caption ?: @"触控布局";
    [self updateCoordinateReadout];
    [self updateCanvasTools];
    [self.preview setNeedsLayout];
}

- (NSDictionary *)keyLayoutSnapshot {
    NCLRKeymap *keymap = NCLRKeymap.shared;
    return @{@"positions": [keymap.positions copy], @"hidden": [keymap.hiddenKeys copy],
             @"bindings": [keymap.bindings copy], @"deletedKeys": [keymap.deletedKeys copy],
             @"menuKeys": [keymap.menuKeys mutableCopy],
             @"triggerModes": [keymap.triggerModes copy] ?: @{},
             @"swipeThrough": [keymap.swipeThroughKeys copy] ?: [NSSet set]};
}

- (void)deleteSelectedKey {
    NSString *key = self.selectedKey;
    if (!key.length || NCLRIsMenuKey(key)) return;
    NSDictionary *before = [self keyLayoutSnapshot];
    if ([NCLRKeymap.shared isMenuCanvasKey:key]) {
        NSMutableArray *kept = [NSMutableArray array];
        for (NSDictionary *item in NCLRKeymap.shared.menuKeys) {
            if (![item[@"id"] isEqual:key]) [kept addObject:item];
        }
        NCLRKeymap.shared.menuKeys = kept;
        [NCLRKeymap.shared.positions removeObjectForKey:key];
    } else {
        [NCLRKeymap.shared.deletedKeys addObject:key];
    }
    [NCLRKeymap.shared.swipeThroughKeys removeObject:key];
    [self pushUndo:before];
    [NCLRKeymap.shared save];
    [self selectKey:nil];
}

- (void)restoreKeyLayoutSnapshot:(NSDictionary *)snapshot {
    NCLRKeymap *keys = NCLRKeymap.shared;
    keys.positions = [snapshot[@"positions"] mutableCopy];
    keys.hiddenKeys = [snapshot[@"hidden"] mutableCopy];
    keys.bindings = [snapshot[@"bindings"] mutableCopy];
    keys.deletedKeys = [snapshot[@"deletedKeys"] mutableCopy];
    keys.menuKeys = [snapshot[@"menuKeys"] mutableCopy] ?: [NSMutableArray array];
    keys.triggerModes = [snapshot[@"triggerModes"] mutableCopy];
    keys.swipeThroughKeys = [snapshot[@"swipeThrough"] mutableCopy] ?: [NSMutableSet set];
    [keys save];
    [self refreshPreviewButtons];
    [self selectKey:self.selectedKey];
}

- (void)triggerChanged:(UISegmentedControl *)sender {
    if (!sender.enabled || self.selectedKey.length == 0) return;
    NCLRKeymap *keymap = NCLRKeymap.shared;
    NSDictionary *before = [self keyLayoutSnapshot];
    if (!keymap.triggerModes) keymap.triggerModes = [NSMutableDictionary dictionary];
    keymap.triggerModes[self.selectedKey] = sender.selectedSegmentIndex == 1 ? @"toggle" : @"tap";
    [self pushUndo:before];
    [keymap save];
}

- (void)swipeThroughChanged:(UISwitch *)sender {
    if (!sender.enabled || self.selectedKey.length == 0) return;
    NCLRKeymap *keymap = NCLRKeymap.shared;
    NSDictionary *before = [self keyLayoutSnapshot];
    if (!keymap.swipeThroughKeys) keymap.swipeThroughKeys = [NSMutableSet set];
    if (sender.on) [keymap.swipeThroughKeys addObject:self.selectedKey];
    else [keymap.swipeThroughKeys removeObject:self.selectedKey];
    [self pushUndo:before];
    [keymap save];
}

- (void)keySizeEditingStarted {
    self.gestureStartPositions = [self keyLayoutSnapshot];
}

- (void)keySizeEditingFinished {
    [self pushUndo:self.gestureStartPositions];
    self.gestureStartPositions = nil;
    [NCLRKeymap.shared save];
}

- (void)keySizeChanged:(UISlider *)sender {
    if (self.selectedKey.length == 0) return;
    NSDictionary *old = NCLRKeymap.shared.positions[self.selectedKey];
    NCLRKeymap.shared.positions[self.selectedKey] = @{
        @"x" : old[@"x"] ?: @0.5,
        @"y" : old[@"y"] ?: @0.5,
        @"size" : @(sender.value),
        @"width" : @(NCLRKeyWidthForPosition(old, self.selectedKey)),
    };
    self.keySizeValue.text = [NSString stringWithFormat:@"%.2f", sender.value];
    if (!sender.isTracking) [NCLRKeymap.shared save];
    [self.preview setNeedsLayout];
}

- (void)keyWidthChanged:(UISlider *)sender {
    if (self.selectedKey.length == 0) return;
    NSDictionary *old = NCLRKeymap.shared.positions[self.selectedKey];
    NCLRKeymap.shared.positions[self.selectedKey] = @{
        @"x" : old[@"x"] ?: @0.5,
        @"y" : old[@"y"] ?: @0.5,
        @"size" : old[@"size"] ?: @0.12,
        @"width" : @(sender.value),
    };
    self.keyWidthValue.text = [NSString stringWithFormat:@"%.2f", sender.value];
    if (!sender.isTracking) [NCLRKeymap.shared save];
    [self.preview setNeedsLayout];
}

- (void)keyVisibleChanged:(UISwitch *)sender {
    if (self.selectedKey.length == 0) return;
    NSDictionary *before = [self keyLayoutSnapshot];
    [NCLRKeymap.shared setHidden:!sender.on forKey:self.selectedKey];
    [self pushUndo:before];
    [NCLRKeymap.shared save];
    [self.preview setNeedsLayout];
}

- (void)updateSelection {
    if (self.selectedKey.length == 0) {
        self.selection.hidden = YES;
        self.resizeHandle.hidden = YES;
        return;
    }
    UIButton *button = self.previewButtons[self.selectedKey];
    if (button == nil) {
        self.selection.hidden = YES;
        self.resizeHandle.hidden = YES;
        return;
    }
    CGRect frame = CGRectInset(button.frame, -3.0, -3.0);
    self.selection.frame = frame;
    self.selection.hidden = NO;
    self.resizeHandle.center = CGPointMake(CGRectGetMaxX(frame), CGRectGetMaxY(frame));
    self.resizeHandle.hidden = NO;
}

- (void)tapKey:(UITapGestureRecognizer *)sender {
    UIButton *button = (UIButton *)sender.view;
    [self selectKey:button.accessibilityIdentifier];
}

- (void)dragKey:(UIPanGestureRecognizer *)sender {
    UIButton *button = (UIButton *)sender.view;
    NSString *key = button.accessibilityIdentifier;
    if (key.length == 0) {
        return;
    }
    CGRect area = [self previewContentRect];
    if (CGRectIsEmpty(area)) return;
    if (sender.state == UIGestureRecognizerStateBegan) {
        [self selectKey:key];
        NSDictionary *savedPosition = NCLRKeymap.shared.positions[key];
        CGFloat x = [savedPosition[@"x"] doubleValue];
        CGFloat y = [savedPosition[@"y"] doubleValue];
        self.dragStartCenter = savedPosition
            ? CGPointMake(area.origin.x + x * area.size.width, area.origin.y + y * area.size.height)
            : button.center;
        self.gestureStartPositions = [self keyLayoutSnapshot];
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    }
    CGPoint translation = [sender translationInView:self.preview];
    CGFloat cx = self.dragStartCenter.x + translation.x;
    CGFloat cy = self.dragStartCenter.y + translation.y;
    CGFloat x = MAX(0.025, MIN(0.975, (cx - area.origin.x) / area.size.width));
    CGFloat y = MAX(0.025, MIN(0.975, (cy - area.origin.y) / area.size.height));
    // Light magnetic snapping: edges and the centres of other keys. It only
    // engages within 1.8% so free placement near a guide still works.
    if (x < 0.043) x = 0.025;
    if (x > 0.957) x = 0.975;
    if (y < 0.043) y = 0.025;
    if (y > 0.957) y = 0.975;
    for (NSString *other in NCLRKeymap.shared.positions) {
        if (![self showsKeyOnCanvas:other] || [other isEqualToString:key] || [NCLRKeymap.shared.deletedKeys containsObject:other]) continue;
        NSDictionary *p = NCLRKeymap.shared.positions[other];
        CGFloat ox = [p[@"x"] doubleValue], oy = [p[@"y"] doubleValue];
        if (fabs(x - ox) < 0.018) x = ox;
        if (fabs(y - oy) < 0.018) y = oy;
    }
    NSDictionary *old = NCLRKeymap.shared.positions[key];
    NCLRKeymap.shared.positions[key] = @{
        @"x" : @(x),
        @"y" : @(y),
        @"size" : old[@"size"] ?: @0.12,
        @"width" : @(NCLRKeyWidthForPosition(old, key)),
    };
    [self updateCoordinateReadout];
    [self.preview setNeedsLayout];
    [self.preview layoutIfNeeded];
    if (sender.state == UIGestureRecognizerStateEnded ||
        sender.state == UIGestureRecognizerStateCancelled) {
        [self pushUndo:self.gestureStartPositions];
        self.gestureStartPositions = nil;
        [NCLRKeymap.shared save];
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
        [self.preview setNeedsLayout];
    }
}

- (void)resizeKey:(UIPanGestureRecognizer *)sender {
    if (sender.state == UIGestureRecognizerStateBegan) {
        self.gestureStartPositions = [self keyLayoutSnapshot];
    }
    if (self.selectedKey.length == 0) {
        return;
    }
    UIButton *button = self.previewButtons[self.selectedKey];
    if (button == nil) {
        return;
    }
    CGPoint point = [sender locationInView:self.preview];
    CGFloat distance = NCLRIsMenuKey(self.selectedKey) ? fabs(point.y - button.center.y)
        : hypot(point.x - button.center.x, point.y - button.center.y);
    CGFloat size = MAX(NCLRIsMenuKey(self.selectedKey) ? 1.0 : 28.0, distance * 2.0);
    CGRect area = [self previewContentRect];
    CGFloat normalized = size / MAX(1.0, area.size.height * (NCLRIsMenuKey(self.selectedKey) ? 1.0 : NCLRKeymap.shared.buttonSize));
    normalized = MAX(0.045, MIN(0.45, normalized));
    NSDictionary *old = NCLRKeymap.shared.positions[self.selectedKey];
    CGFloat oldWidth = NCLRKeyWidthForPosition(old, self.selectedKey);
    CGFloat oldSize = [old[@"size"] doubleValue];
    CGFloat width = normalized * (oldSize > 0.0 ? oldWidth / oldSize : 1.0);
    width = MAX(0.045, MIN(1.0, width));
    NCLRKeymap.shared.positions[self.selectedKey] = @{
        @"x" : old[@"x"] ?: @0.5,
        @"y" : old[@"y"] ?: @0.5,
        @"size" : @(normalized),
        @"width" : @(width),
    };
    if (sender.state == UIGestureRecognizerStateEnded ||
        sender.state == UIGestureRecognizerStateCancelled) {
        [self pushUndo:self.gestureStartPositions];
        self.gestureStartPositions = nil;
        [NCLRKeymap.shared save];
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    }
    [self.preview setNeedsLayout];
}

- (void)pushUndo:(NSDictionary *)snapshot {
    if (snapshot == nil || [snapshot isEqualToDictionary:[self keyLayoutSnapshot]]) return;
    [self.undoStack addObject:snapshot];
    if (self.undoStack.count > 30) [self.undoStack removeObjectAtIndex:0];
    [self.redoStack removeAllObjects];
    [self updateCanvasTools];
}

- (void)undoTapped {
    if (self.undoStack.count == 0) return;
    NSDictionary *previous = self.undoStack.lastObject;
    [self.undoStack removeLastObject];
    [self.redoStack addObject:[self keyLayoutSnapshot]];
    [self restoreKeyLayoutSnapshot:previous];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
}

- (void)redoTapped {
    if (self.redoStack.count == 0) return;
    NSDictionary *next = self.redoStack.lastObject;
    [self.redoStack removeLastObject];
    [self.undoStack addObject:[self keyLayoutSnapshot]];
    [self restoreKeyLayoutSnapshot:next];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
}

- (void)toggleGrid {
    self.grid.hidden = !self.grid.hidden;
    [self updateCanvasTools];
}

- (void)resetLayoutTapped {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"重置布局"
                                                                   message:@"当前预设的位置和显隐会被恢复为默认值。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"重置" style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        NSDictionary *before = [self keyLayoutSnapshot];
        [NCLRKeymap.shared resetLayout];
        [self pushUndo:before];
        [NCLRKeymap.shared save];
        [self selectKey:self.selectedKey];
        [self.preview setNeedsLayout];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSArray<NSString *> *)controlKeys {
    return @[@"move", @"jump", @"sneak", @"sprint", @"attack",
             @"use", @"inventory", @"chat", @"pause", @"settings",
             @"debug", @"perspective", @"offhand", @"shield", @"keyboard"];
}

- (void)deadzoneChanged:(UISlider *)slider {
    NCLRKeymap.shared.joystickDeadzone = slider.value;
    self.deadzoneValue.text = [NSString stringWithFormat:@"%.0f%%", slider.value * 100.0];
}

- (void)sprintButtonChanged:(UISwitch *)sender {
    NCLRKeymap.shared.sprintButton = sender.on;
}

- (void)leftHandedChanged:(UISwitch *)sender {
    NCLRKeymap.shared.leftHanded = sender.on;
}

- (void)joystickSprintChanged:(UISwitch *)sender {
    NCLRKeymap.shared.joystickSprint = sender.on;
}

- (void)sensitivityChanged:(UISlider *)slider {
    NCLRKeymap.shared.sensitivity = slider.value;
    self.sensitivityValue.text = [NSString stringWithFormat:@"%.1fx", slider.value];
}

- (void)iconLabelsChanged:(UISwitch *)sender {
    NCLRKeymap.shared.iconLabels = sender.on;
}

- (void)styleChanged:(UISegmentedControl *)control {
    NCLRKeymap.shared.buttonStyle = control.selectedSegmentIndex;
}

- (void)presetChanged:(UISegmentedControl *)control {
    NSArray<NSString *> *presets = @[@"fcl", @"classic", @"minimal"];
    NSInteger index = MAX(0, MIN((NSInteger)presets.count - 1, control.selectedSegmentIndex));
    [NCLRKeymap.shared applyPreset:presets[index]];
    [NCLRKeymap.shared save];
    for (NSString *key in self.visibilitySwitches) {
        self.visibilitySwitches[key].on = ![NCLRKeymap.shared isHidden:key];
    }
    [self.preview setNeedsLayout];
    [self.view layoutIfNeeded];
}

- (void)visibilityChanged:(UISwitch *)sender {
    NSArray<NSString *> *keys = [self controlKeys];
    if (sender.tag < 0 || sender.tag >= (NSInteger)keys.count) return;
    NSString *key = keys[sender.tag];
    [NCLRKeymap.shared setHidden:!sender.on forKey:key];
    [NCLRKeymap.shared save];
    UIButton *preview = self.previewButtons[key];
    preview.alpha = sender.on ? 1.0 : 0.22;
}

- (void)exportKeymap {
    [NCLRKeymap.shared save];
    NSURL *url = [NSURL fileURLWithPath:NCLRKeymap.shared.path];
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[url] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.view;
    share.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2.0, 80.0, 1.0, 1.0);
    [self presentViewController:share animated:YES completion:nil];
}

- (void)importKeymap {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (url == nil) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSString *path = NCLRKeymap.shared.path;
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    NSError *error = nil;
    BOOL ok = [[NSFileManager defaultManager] copyItemAtURL:url
                                                     toURL:[NSURL fileURLWithPath:path]
                                                     error:&error];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (ok) {
        [NCLRKeymap.shared load];
    }
    NSString *message = ok ? @"已导入，退出触控编辑再进入即可看到新布局。"
                           : (error.localizedDescription ?: @"无法导入");
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:ok ? @"导入成功" : @"导入失败"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)opacityChanged:(UISlider *)slider {
    self.opacityValue.text = [NSString stringWithFormat:@"%.0f%%", slider.value * 100.0];
}

- (void)modeChanged:(UISegmentedControl *)control {
}

- (void)dynamicChanged:(UISwitch *)sender {
}

- (void)editKeyboardOverlay {
    NCLRKeymap *keys = NCLRKeymap.shared;
    [keys.hiddenKeys removeObject:@"keyboard"];
    [keys.deletedKeys removeObject:@"keyboard"];
    if (keys.bindings[@"keyboard"] == nil) keys.bindings[@"keyboard"] = @"键盘";
    if (keys.positions[@"keyboard"] == nil) {
        keys.positions[@"keyboard"] = @{ @"x" : @0.66, @"y" : @0.12,
                                          @"size" : @0.075, @"width" : @0.075 };
    }
    [keys save];
    [self refreshPreviewButtons];
    [self selectKey:@"keyboard"];
    [self.preview setNeedsLayout];
    [self.view layoutIfNeeded];
    UIButton *button = self.previewButtons[@"keyboard"];
    if (button) {
        CGRect target = [button convertRect:button.bounds toView:self.scroll];
        [self.scroll scrollRectToVisible:CGRectInset(target, -20.0, -20.0) animated:YES];
    }
}

- (void)addKeyTapped {
    [NCLRKeyPickerController presentFrom:self title:@"添加触控键" onPick:^(NSString *picked) {
        NSString *keyId = [picked isEqualToString:@"键盘"] ? @"keyboard" : picked;
        NSString *label = [keyId isEqualToString:@"keyboard"] ? @"系统键盘" : picked;
        NSDictionary *before = [self keyLayoutSnapshot];
        NSInteger screen = self.layoutScreenControl.selectedSegmentIndex;
        NSString *selected = keyId;
        if (screen == 1 || screen == 2) {
            selected = [NCLRKeymap.shared addMenuKey:keyId label:label screen:screen];
        } else {
            [NCLRKeymap.shared addKey:keyId label:label];
        }
        [self pushUndo:before];
        [NCLRKeymap.shared save];
        [self refreshPreviewButtons];
        [self selectKey:selected];
    }];
}
- (void)editKey:(UIButton *)sender {
    NSArray<NSString *> *keys = @[@"move", @"jump", @"sneak", @"sprint", @"attack",
                                  @"use", @"inventory", @"chat", @"pause", @"settings",
                                  @"debug", @"perspective", @"offhand", @"shield", @"keyboard"];
    NSArray<NSString *> *names = @[@"移动摇杆", @"跳跃", @"潜行", @"冲刺", @"攻击",
                                   @"使用", @"背包", @"聊天", @"暂停", @"触控设置",
                                   @"调试", @"视角", @"副手", @"盾牌", @"系统键盘"];
    if (sender.tag < 0 || sender.tag >= (NSInteger)keys.count) {
        return;
    }
    NSString *key = keys[sender.tag];
    __weak UIButton *weakSender = sender;
    [NCLRKeyPickerController presentFrom:self title:names[sender.tag] onPick:^(NSString *picked) {
        NCLRKeymap.shared.bindings[key] = picked;
        [weakSender setTitle:picked forState:UIControlStateNormal];
    }];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [UIView performWithoutAnimation:^{
        CGFloat height = self.view.bounds.size.height;
        self.previewHeight.constant = self.canvasFullscreen ? MAX(150.0, self.scroll.bounds.size.height - 110.0)
                                                            : MAX(170.0, MIN(410.0, height * 0.58));
        [self.view layoutIfNeeded];
    }];
}

- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
    return YES;
}

- (CGRect)previewContentRect {
    if (!self.canvasFullscreen) return self.preview.bounds;
    return UIEdgeInsetsInsetRect(self.preview.bounds, UIEdgeInsetsMake(10.0, 10.0, 10.0, 10.0));
}

- (void)toggleCanvas {
    self.canvasFullscreen = !self.canvasFullscreen;
    for (UIView *view in self.stack.arrangedSubviews) {
        view.hidden = self.canvasFullscreen && view != self.editorWorkspace;
    }
    self.editorInspector.hidden = self.canvasFullscreen;
    if (self.canvasFullscreen) {
        self.inspectorWidth.active = NO;
        self.editorWorkspace.axis = UILayoutConstraintAxisVertical;
    }
    NSString *symbol = self.canvasFullscreen ? @"arrow.down.right.and.arrow.up.left" : @"arrow.up.left.and.arrow.down.right";
    [self.canvasClose setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    self.canvasClose.accessibilityLabel = self.canvasFullscreen ? @"退出全屏" : @"全屏编辑";
    [self.preview setNeedsLayout];
    self.scroll.scrollEnabled = !self.canvasFullscreen;
    if (self.canvasFullscreen) [self.scroll setContentOffset:CGPointZero animated:NO];
    if (self.canvasFullscreen) {
        self.previewCard.backgroundColor = NCLRSurface();
        self.previewCard.layer.cornerRadius = 0.0;
        self.preview.backgroundColor = NCLRSunkenSurface();
        self.preview.layer.cornerRadius = 0.0;
        self.stackLeading.constant = 0.0;
        self.stackTrailing.constant = 0.0;
        self.previewHeight.constant = MAX(150.0, self.scroll.bounds.size.height - 110.0);
    } else {
        self.previewCard.backgroundColor = NCLRSurface();
        self.previewCard.layer.cornerRadius = 10.0;
        self.preview.backgroundColor = NCLRSunkenSurface();
        self.preview.layer.cornerRadius = 8.0;
        self.stackLeading.constant = 24.0;
        self.stackTrailing.constant = -24.0;
        self.previewHeight.constant = MAX(170.0, MIN(410.0, self.view.bounds.size.height * 0.58));
    }
    [self.preview setNeedsLayout];
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [self.view layoutIfNeeded];
    } else {
        [UIView animateWithDuration:0.25 delay:0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseInOut
                         animations:^{ [self.view layoutIfNeeded]; } completion:nil];
    }
}
- (void)saveKeymap {
    NCLRKeymap.shared.buttonSize = self.sizeSlider.value;
    NCLRKeymap.shared.opacity = self.opacitySlider.value;
    NCLRKeymap.shared.touchMode = @[@"crosshair", @"tap", @"dpad"][MAX(0, self.modeControl.selectedSegmentIndex)];
    NCLRKeymap.shared.dynamicJoystick = self.dynamicSwitch.on;
    NCLRKeymap.shared.leftHanded = self.leftHandedSwitch.on;
    NCLRKeymap.shared.joystickSprint = self.joystickSprintSwitch.on;
    NCLRKeymap.shared.sensitivity = self.sensitivitySlider.value;
    NCLRKeymap.shared.joystickDeadzone = self.deadzoneSlider.value;
    NCLRKeymap.shared.sprintButton = self.sprintButtonSwitch.on;
    NCLRKeymap.shared.buttonStyle = self.styleControl.selectedSegmentIndex;
    NCLRKeymap.shared.iconLabels = self.iconLabelsSwitch.on;
    [NCLRKeymap.shared save];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已保存"
                                                                   message:[NSString stringWithFormat:
                                                                    @"触控界面已写入：\n%@", NCLRKeymap.shared.path]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)exitKeymap {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

#pragma mark - Root

static NSString *NCLRSHA1Hex(NSData *data) {
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA1_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

// First-run downloads run on a background URLSession. The system keeps moving
// the bytes while the app is suspended or the screen is locked, and relaunches
// the app for the last events, so a locked iPad keeps downloading instead of
// stopping at the first suspension. Each task carries its destination and
// SHA-1 in its task description: that survives a relaunch, and the delegate
// can finish a file without the waiting code that asked for it.
static NSString *const NCLRBackgroundSessionIdentifier = @"cn.mcfhm.launcher.resources";

@interface NCLRBackgroundDownloads : NSObject <NSURLSessionDownloadDelegate>
@property (atomic, assign) BOOL cancelled;
@property (nonatomic, strong) NSURLSession *session;
/// 前台用的普通会话。后台会话要经过 nsurlsessiond 排队，小文件会被压到几条连接。
@property (nonatomic, strong) NSURLSession *fastSession;
@property (nonatomic, strong) NSMutableDictionary<NSString *, void (^)(NSData *, NSString *)> *waiters;
@property (nonatomic, copy) void (^backgroundCompletion)(void);
+ (instancetype)shared;
- (NSData *)downloadURL:(NSURL *)url
                 toPath:(NSString *)path
               expected:(NSString *)sha1
               received:(void (^)(unsigned long long bytes))received
                  error:(NSString **)error;
- (void)cancel;
- (void)handleEventsForBackgroundURLSession:(void (^)(void))completionHandler;
@end

@implementation NCLRBackgroundDownloads {
    NSInteger _fastSessionLimit;
    NSOperationQueue *_callbackQueue;
}
+ (instancetype)shared {
    static NCLRBackgroundDownloads *downloads = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ downloads = [[NCLRBackgroundDownloads alloc] init]; });
    return downloads;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _waiters = [NSMutableDictionary dictionary];
        // 并发拉到 64 之后，64 个下载操作会各自阻塞一个线程等信号量。GCD 每个
        // QoS 只给 64 个线程，如果回调也落在同一档，回调就没线程可用、信号量
        // 永远等不到，整条下载卡死。把回调固定到 userInitiated 档（另一套线程
        // 池），下载操作留在 utility 档，两边不会互相抢。
        _callbackQueue = [[NSOperationQueue alloc] init];
        _callbackQueue.maxConcurrentOperationCount = 8;
        _callbackQueue.qualityOfService = NSQualityOfServiceUserInitiated;
        NSURLSessionConfiguration *configuration =
            [NSURLSessionConfiguration backgroundSessionConfigurationWithIdentifier:
                NCLRBackgroundSessionIdentifier];
        configuration.sessionSendsLaunchEvents = YES;
        configuration.discretionary = NO;
        configuration.timeoutIntervalForRequest = 30.0;
        configuration.timeoutIntervalForResource = 900.0;
        // 同一台主机上放开连接数，否则系统默认值会把并发压回去。
        configuration.HTTPMaximumConnectionsPerHost = NCLRResourceDownloadConcurrency();
        _session = [NSURLSession sessionWithConfiguration:configuration
                                                 delegate:self
                                            delegateQueue:_callbackQueue];

    }
    return self;
}

// 前台会话的连接上限同样跟着 NCLRResourceDownloadConcurrency()（已固定 64）。
- (NSURLSession *)fastSessionForCurrentConcurrency {
    NSInteger limit = NCLRResourceDownloadConcurrency();
    @synchronized (self) {
        if (_fastSession == nil || _fastSessionLimit != limit) {
            [_fastSession finishTasksAndInvalidate];
            NSURLSessionConfiguration *fast = [NSURLSessionConfiguration defaultSessionConfiguration];
            fast.URLCache = nil;
            fast.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
            fast.timeoutIntervalForRequest = 20.0;
            fast.timeoutIntervalForResource = 300.0;
            fast.HTTPMaximumConnectionsPerHost = limit;
            _fastSession = [NSURLSession sessionWithConfiguration:fast
                                                         delegate:self
                                                    delegateQueue:_callbackQueue];
            _fastSessionLimit = limit;
        }
        return _fastSession;
    }
}

- (NSData *)downloadURL:(NSURL *)url
                 toPath:(NSString *)path
               expected:(NSString *)sha1
               received:(void (^)(unsigned long long))received
                  error:(NSString **)error {
    if (self.cancelled) {
        if (error) *error = @"下载已取消";
        return nil;
    }
    if (![url.scheme.lowercaseString isEqualToString:@"https"] || url.host.length == 0) {
        if (error) *error = @"下载地址无效";
        return nil;
    }
    NSString *failure = @"无响应";
    // 单次尝试最多等 45 秒。这段以前没有超时：后台会话一旦被系统挂起，等信号的
    // 循环就永远转下去，外面 waitUntilAllOperationsAreFinished 跟着死等，表现就是
    // 进度条卡住不动。超时后取消任务，交给下一次尝试。
    const NSTimeInterval attemptTimeout = 45.0;
    for (int attempt = 0; attempt < 3; attempt++) {
        if (self.cancelled) break;
        __block NSData *result = nil;
        __block NSString *attemptError = nil;
        dispatch_semaphore_t finished = dispatch_semaphore_create(0);
        // 每次尝试用独立 token，上一次被取消的任务晚到的回调不会撞上新的等待者。
        NSString *token = NSUUID.UUID.UUIDString;
        NSDictionary *info = @{ @"path": path ?: @"", @"sha1": sha1 ?: @"", @"id": token };
        NSData *infoData = [NSJSONSerialization dataWithJSONObject:info options:0 error:nil];
        NSString *description = infoData
            ? [[NSString alloc] initWithData:infoData encoding:NSUTF8StringEncoding] : token;

        // 前台用普通会话：后台会话所有任务都要经过 nsurlsessiond 排队，几千个小
        // 文件会被压到只剩几条连接在动，并发调到 64 也不会更快，反而更容易卡住。
        NSURLSession *session = self.session;
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
            session = [self fastSessionForCurrentConcurrency];
        }
        NSURLSessionDownloadTask *task = [session downloadTaskWithURL:url];
        task.taskDescription = description;
        @synchronized (self.waiters) {
            self.waiters[token] = ^(NSData *data, NSString *problem) {
                result = data;
                attemptError = problem;
                dispatch_semaphore_signal(finished);
            };
        }
        [task resume];
        // 这是「空闲」超时而不是总时长：只要字节还在涨就一直等下去。client.jar
        // 有几十 MB，蜂窝网下半分钟才传一半是常事，按总时长卡会把正常下载掐断，
        // 三次重试全废。
        NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + attemptTimeout;
        int64_t lastBytes = -1;
        while (dispatch_semaphore_wait(finished,
                dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC))) {
            int64_t moved = task.countOfBytesReceived;
            if (moved != lastBytes) {
                lastBytes = moved;
                deadline = NSProcessInfo.processInfo.systemUptime + attemptTimeout;
            }
            if (received) received((unsigned long long)MAX(0, moved));
            if (self.cancelled) {
                [task cancel];
                break;
            }
            if (NSProcessInfo.processInfo.systemUptime > deadline) {
                [task cancel];
                attemptError = @"下载停滞超时";
                break;
            }
        }
        @synchronized (self.waiters) {
            [self.waiters removeObjectForKey:token];
        }
        if (result != nil) return result;
        if (attemptError.length) failure = attemptError;
        if (self.cancelled) break;
    }
    if (error) *error = self.cancelled ? @"下载已取消"
        : [NSString stringWithFormat:@"下载失败：%@（%@）", url.lastPathComponent, failure];
    return nil;
}

- (void)cancel {
    self.cancelled = YES;
    NSArray<NSURLSession *> *sessions = self.fastSession ? @[self.session, self.fastSession] : @[self.session];
    for (NSURLSession *session in sessions) {
        [session getTasksWithCompletionHandler:
            ^(NSArray<NSURLSessionDataTask *> *dataTasks,
              NSArray<NSURLSessionUploadTask *> *uploadTasks,
              NSArray<NSURLSessionDownloadTask *> *downloadTasks) {
            for (NSURLSessionTask *task in downloadTasks) [task cancel];
        }];
    }
}

- (void)handleEventsForBackgroundURLSession:(void (^)(void))completionHandler {
    self.backgroundCompletion = completionHandler;
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didFinishDownloadingToURL:(NSURL *)location {
    NSDictionary *info = nil;
    NSString *description = downloadTask.taskDescription;
    if (description.length) {
        id json = [NSJSONSerialization JSONObjectWithData:
            [description dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if ([json isKindOfClass:NSDictionary.class]) info = json;
    }
    NSString *destination = NCLRString(info[@"path"]);
    NSString *expected = NCLRString(info[@"sha1"]);
    // 这里必须把字节读进内存。location 指向系统临时文件，代理方法一返回 iOS 就
    // 会删掉它；用 NSDataReadingMappedIfSafe 拿到的是映射，文件没了之后再读
    // （调用方还要算长度、交给 JSON 解析）就是访问已释放的映射，真机上会崩。
    NSData *data = [NSData dataWithContentsOfURL:location
                                         options:NSDataReadingUncached
                                           error:nil];
    NSString *problem = nil;
    if (data == nil) {
        problem = @"下载文件不可读";
    } else if (expected.length && ![NCLRSHA1Hex(data) isEqualToString:expected]) {
        problem = @"下载文件 SHA-1 校验失败";
    } else if (destination.length) {
        NCLRCreateDirectory([destination stringByDeletingLastPathComponent]);
        if (![data writeToFile:destination atomically:YES]) {
            problem = @"无法写入下载文件";
        }
    }
    NSString *token = NCLRString(info[@"id"]);
    if (token.length == 0) token = description ?: @"";
    @synchronized (self.waiters) {
        void (^waiter)(NSData *, NSString *) = self.waiters[token];
        if (waiter) {
            [self.waiters removeObjectForKey:token];
            waiter(problem ? nil : data, problem);
        }
    }
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    if (error == nil) return;
    NSString *description = task.taskDescription ?: @"";
    NSString *token = description;
    id json = description.length
        ? [NSJSONSerialization JSONObjectWithData:[description dataUsingEncoding:NSUTF8StringEncoding]
                                          options:0 error:nil]
        : nil;
    if ([json isKindOfClass:NSDictionary.class] && NCLRString(json[@"id"]).length > 0) {
        token = NCLRString(json[@"id"]);
    }
    @synchronized (self.waiters) {
        void (^waiter)(NSData *, NSString *) = self.waiters[token];
        if (waiter) {
            [self.waiters removeObjectForKey:token];
            waiter(nil, error.localizedDescription ?: @"下载中断");
        }
    }
}

- (void)URLSessionDidFinishEventsForBackgroundURLSession:(NSURLSession *)session {
    void (^handler)(void) = self.backgroundCompletion;
    self.backgroundCompletion = nil;
    if (handler) dispatch_async(dispatch_get_main_queue(), handler);
}
@end

/// First-run resource preparation: official jar and assets in, hzr-device out.
/// Runs on a background queue; progress strings go back to the main queue.
@implementation NCLRResourcePreparer {
    dispatch_queue_t _queue;
}
+ (instancetype)shared {
    static NCLRResourcePreparer *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[NCLRResourcePreparer alloc] init]; });
    return shared;
}
- (instancetype)init {
    self = [super init];
    if (self) _queue = dispatch_queue_create("cn.mcfhm.launcher.prepare", DISPATCH_QUEUE_SERIAL);
    return self;
}
- (void)cancel {
    if (!self.preparing || !self.cancellable || self.cancelRequested) return;
    @synchronized (self) {
        self.cancelRequested = YES;
        [[NCLRBackgroundDownloads shared] cancel];
        [self.downloadSession invalidateAndCancel];
    }
}

- (NSData *)download:(NSString *)url error:(NSString **)error {
    return [self download:url error:error received:nil];
}

/// 先走加速线路，失败再回官方，避免镜像抖一下就把玩家卡死。
- (NSData *)downloadWithMirror:(NSString *)url error:(NSString **)error {
    NSString *mirrored = [FHMApi.shared mirrorURLForURL:url];
    NSData *data = [self download:mirrored error:error received:nil];
    if (data == nil && ![mirrored isEqualToString:url]) {
        data = [self download:url error:error received:nil];
    }
    return data;
}

- (NSData *)download:(NSString *)url error:(NSString **)error
             received:(void (^)(unsigned long long bytes))received {
    NSURL *address = [NSURL URLWithString:url];
    if (![address.scheme.lowercaseString isEqualToString:@"https"] || address.host.length == 0) {
        if (error) *error = @"下载地址无效";
        return nil;
    }
    __block NSString *failure = @"无响应";
    for (int attempt = 0; attempt < 3 && !self.cancelRequested; attempt++) {
        dispatch_semaphore_t finished = dispatch_semaphore_create(0);
        __block NSData *result = nil;
        NSURLSessionDataTask *task = nil;
        @synchronized (self) {
            if (self.cancelRequested) break;
            task = [self.downloadSession dataTaskWithURL:address
                completionHandler:^(NSData *data, NSURLResponse *response, NSError *networkError) {
                    NSInteger status = [(NSHTTPURLResponse *)response statusCode];
                    if (networkError == nil && status == 200) result = data;
                    else failure = networkError.localizedDescription ?: [NSString stringWithFormat:@"HTTP %ld", (long)status];
                    dispatch_semaphore_signal(finished);
                }];
            [task resume];
        }
        if (task == nil) break;
        if (received) {
            while (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC))) {
                received((unsigned long long)MAX(0, task.countOfBytesReceived));
            }
        } else {
            dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
        }
        if (!self.cancelRequested && result != nil) return result;
        if (received) received(0);
    }
    if (error) *error = self.cancelRequested ? @"下载已取消"
        : [NSString stringWithFormat:@"下载失败：%@（%@）", address.lastPathComponent, failure];
    return nil;
}

- (NSData *)verifiedFile:(NSString *)path metadata:(NSDictionary *)metadata error:(NSString **)error {
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    NSString *hash = metadata[@"sha1"];
    if (data != nil && [NCLRSHA1Hex(data) isEqualToString:hash]) return data;
    NSString *urlString = NCLRString(metadata[@"url"]);
    NSURL *url = urlString.length ? [NSURL URLWithString:urlString] : nil;
    if (url == nil) {
        if (error) *error = @"下载地址无效";
        return nil;
    }
    // The background downloader verifies the SHA-1 and writes the file itself,
    // so the transfer keeps going while the app is suspended.
    NSString *mirrored = [FHMApi.shared mirrorURLForURL:urlString];
    data = [[NCLRBackgroundDownloads shared] downloadURL:[NSURL URLWithString:mirrored]
                                                  toPath:path
                                                expected:hash
                                                received:nil
                                                   error:error];
    if (data == nil && ![mirrored isEqualToString:urlString]) {
        // 加速线路挂了就回官方，玩家不该因为镜像抖一下就卡住。
        data = [[NCLRBackgroundDownloads shared] downloadURL:url
                                                      toPath:path
                                                    expected:hash
                                                    received:nil
                                                       error:error];
    }
    return data;
}

- (void)prepareWithProgress:(void (^)(NSString *))progress
                 completion:(void (^)(NSString *))completion {
    if (self.preparing) return;
    self.preparing = YES;
    // Generating the tables from the jar takes minutes on a phone; a locked
    // screen would suspend the app and stall it, so keep the display awake.
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    self.cancellable = YES;
    self.cancelRequested = NO;
    [NCLRBackgroundDownloads shared].cancelled = NO;
    self.progressValue = 0;
    self.lastLine = @"准备游戏资源";
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.URLCache = nil;
    configuration.timeoutIntervalForRequest = 20;
    configuration.timeoutIntervalForResource = 180;
    // One asset host (resources.download.minecraft.net) serves every object, so
    // the per-host connection limit has to follow the concurrency setting.
    configuration.HTTPMaximumConnectionsPerHost = NCLRResourceDownloadConcurrency();
    self.downloadSession = [NSURLSession sessionWithConfiguration:configuration];

    dispatch_async(_queue, ^{
        void (^finish)(NSString *) = ^(NSString *error) {
            @synchronized (self) {
                if (!self.cancelRequested) [self.downloadSession finishTasksAndInvalidate];
                self.downloadSession = nil;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                NSString *result = self.cancelRequested ? @"下载已取消" : error;
                UIApplication.sharedApplication.idleTimerDisabled = NO;
                self.cancellable = NO;
                self.preparing = NO;
                self.lastLine = result ?: @"资源准备完成";
                if (!result) self.progressValue = 1.0;
                [[NSNotificationCenter defaultCenter] postNotificationName:NCLRPrepareFinishedNotification
                                                                    object:self userInfo:@{@"status": self.lastLine}];
                if (completion) completion(result);
            });
        };
        void (^report)(NSString *, float) = ^(NSString *line, float value) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.cancelRequested) return;
                self.lastLine = line;
                self.progressValue = value;
                [[NSNotificationCenter defaultCenter] postNotificationName:NCLRPrepareProgressNotification
                                                                    object:self userInfo:@{@"line": line}];
                if (progress) progress(line);
            });
        };
        NSString *cache = [NCLRDocuments() stringByAppendingPathComponent:@".nclr-cache"];
        NSString *jarPath = [cache stringByAppendingPathComponent:@"client.jar"];
        NSString *indexPath = [cache stringByAppendingPathComponent:@"index.json"];
        NSString *objects = [cache stringByAppendingPathComponent:@"objects"];
        NSString *out = [NCLRDocuments() stringByAppendingPathComponent:@"horizon-client/26.3"];
        NCLRCreateDirectory(cache);
        NCLRCreateDirectory(objects);
        NSString *error = nil;

        report(@"读取 Mojang 版本清单…", 0.01);
        NSData *manifestData = [self downloadWithMirror:@"https://piston-meta.mojang.com/mc/game/version_manifest_v2.json" error:&error];
        if (manifestData == nil) { finish(error); return; }
        id manifest = [NSJSONSerialization JSONObjectWithData:manifestData options:0 error:nil];
        id versions = [manifest isKindOfClass:NSDictionary.class] ? manifest[@"versions"] : nil;
        if (![versions isKindOfClass:NSArray.class]) { finish(@"Mojang 版本清单格式无效"); return; }
        NSString *versionURL = nil;
        for (id version in versions) {
            if ([version isKindOfClass:NSDictionary.class] &&
                [NCLRString(version[@"id"]) isEqualToString:@"26.3"]) {
                versionURL = NCLRString(version[@"url"]);
                break;
            }
        }
        if (versionURL == nil) { finish(@"Mojang 清单里没有 26.3"); return; }

        report(@"读取 26.3 版本信息…", 0.02);
        NSData *versionData = [self downloadWithMirror:versionURL error:&error];
        if (versionData == nil) { finish(error); return; }
        id version = [NSJSONSerialization JSONObjectWithData:versionData options:0 error:nil];
        id downloads = [version isKindOfClass:NSDictionary.class] ? version[@"downloads"] : nil;
        id client = [downloads isKindOfClass:NSDictionary.class] ? downloads[@"client"] : nil;
        id assets = [version isKindOfClass:NSDictionary.class] ? version[@"assetIndex"] : nil;
        if (![client isKindOfClass:NSDictionary.class] || ![assets isKindOfClass:NSDictionary.class] ||
            !NCLRString(client[@"url"]) || !NCLRString(assets[@"url"]) ||
            !NCLRString(client[@"sha1"]) || !NCLRString(assets[@"sha1"])) {
            finish(@"版本信息缺少有效的 client/assetIndex");
            return;
        }

        report(@"检查 client.jar…", 0.03);
        if ([self verifiedFile:jarPath metadata:client error:&error] == nil) { finish(error); return; }

        report(@"检查资源索引…", 0.04);
        NSData *indexData = [self verifiedFile:indexPath metadata:assets error:&error];
        if (indexData == nil) { finish(error); return; }
        id index = [NSJSONSerialization JSONObjectWithData:indexData options:0 error:nil];
        NSDictionary *objectsMap = [index isKindOfClass:NSDictionary.class] ? index[@"objects"] : nil;
        if (![objectsMap isKindOfClass:NSDictionary.class] || objectsMap.count == 0) {
            finish(@"资源索引缺少资源列表");
            return;
        }
        NSArray<NSString *> *names = [objectsMap.allKeys sortedArrayUsingSelector:@selector(compare:)];
        NSMutableDictionary<NSString *, NSNumber *> *sizes = [NSMutableDictionary dictionary];
        NSCharacterSet *invalidHashCharacters = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet];
        for (NSString *name in names) {
            id object = objectsMap[name];
            NSString *hash = [object isKindOfClass:NSDictionary.class] ? NCLRString(object[@"hash"]) : nil;
            NSNumber *size = hash ? object[@"size"] : nil;
            if (hash.length != 40 || [hash rangeOfCharacterFromSet:invalidHashCharacters].location != NSNotFound ||
                ![size isKindOfClass:NSNumber.class] || size.longLongValue < 0 ||
                (sizes[hash] && ![sizes[hash] isEqualToNumber:size])) {
                finish(@"资源索引中的校验值或文件大小无效");
                return;
            }
            sizes[hash] = size;
        }

        NSOperationQueue *assetQueue = [[NSOperationQueue alloc] init];
        assetQueue.maxConcurrentOperationCount = NCLRResourceDownloadConcurrency();
        // 每个操作都会阻塞在信号量上等一个文件，64 路就是 64 个线程。压到
        // utility 档，和下载回调的 userInitiated 档分开，避免撞上每档 64 线程
        // 的上限之后互相等死。
        assetQueue.qualityOfService = NSQualityOfServiceUtility;
        NSMutableArray<NSString *> *pending = [NSMutableArray array];
        unsigned long long totalBytes = 0;
        unsigned long long cachedBytes = 0;
        report(@"校验本地资源缓存…", 0.05);
        for (NSString *hash in sizes) {
            @autoreleasepool {
                if (self.cancelRequested) { finish(@"下载已取消"); return; }
                unsigned long long size = sizes[hash].unsignedLongLongValue;
                totalBytes += size;
                NSString *file = [[objects stringByAppendingPathComponent:[hash substringToIndex:2]]
                                  stringByAppendingPathComponent:hash];
                NSData *cached = [NSData dataWithContentsOfFile:file options:NSDataReadingMappedIfSafe error:nil];
                if (cached && cached.length == size && [NCLRSHA1Hex(cached) isEqualToString:hash]) cachedBytes += size;
                else [pending addObject:hash];
            }
        }

        NSLock *state = [[NSLock alloc] init];
        __block NSUInteger done = sizes.count - pending.count;
        __block unsigned long long transferred = 0;
        NSMutableDictionary<NSString *, NSNumber *> *inFlight = [NSMutableDictionary dictionary];
        __block NSTimeInterval lastUpdate = 0;
        __block NSString *assetError = nil;
        NSTimeInterval started = NSProcessInfo.processInfo.systemUptime;
        unsigned long long expectedBytes = totalBytes;
        unsigned long long bytesOnDisk = cachedBytes;
        void (^reportAssets)(NSTimeInterval) = ^(NSTimeInterval now) {
            unsigned long long currentBytes = transferred;
            for (NSNumber *bytes in inFlight.objectEnumerator) currentBytes += bytes.unsignedLongLongValue;
            float fraction = expectedBytes ? (double)(bytesOnDisk + currentBytes) / expectedBytes : (double)done / sizes.count;
            NSString *speed = [NSByteCountFormatter stringFromByteCount:currentBytes / MAX(0.25, now - started)
                                                             countStyle:NSByteCountFormatterCountStyleFile];
            report([NSString stringWithFormat:@"下载资源 %lu/%lu · %@/s · %d%%",
                    (unsigned long)done, (unsigned long)sizes.count, speed, (int)(100 * fraction)],
                   0.05 + 0.85 * fraction);
        };
        reportAssets(started);
        for (NSString *hash in pending) {
            [assetQueue addOperationWithBlock:^{
                @autoreleasepool {
                    [state lock];
                    BOOL stopped = assetError != nil || self.cancelRequested;
                    [state unlock];
                    if (stopped) return;

                    NSString *prefix = [hash substringToIndex:2];
                    NSString *folder = [objects stringByAppendingPathComponent:prefix];
                    NCLRCreateDirectory(folder);
                    NSString *file = [folder stringByAppendingPathComponent:hash];
                    NSString *official = [NSString stringWithFormat:
                        @"https://resources.download.minecraft.net/%@/%@", prefix, hash];
                    // 加速线路按同样路径反代；线路故障时下面会回官方重试一次。
                    NSString *url = [FHMApi.shared mirrorURLForURL:official];
                    NSString *oneError = nil;
                    void (^onBytes)(unsigned long long) = ^(unsigned long long bytes) {
                        [state lock];
                        inFlight[hash] = @(MIN(bytes, sizes[hash].unsignedLongLongValue));
                        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                        if (!assetError && now - lastUpdate >= 0.12) {
                            lastUpdate = now;
                            reportAssets(now);
                        }
                        [state unlock];
                    };
                    NSData *data = [[NCLRBackgroundDownloads shared]
                        downloadURL:[NSURL URLWithString:url]
                             toPath:file
                           expected:hash
                           received:onBytes
                              error:&oneError];
                    if (!self.cancelRequested && data == nil && ![url isEqualToString:official]) {
                        oneError = nil;
                        data = [[NCLRBackgroundDownloads shared]
                            downloadURL:[NSURL URLWithString:official]
                                 toPath:file
                               expected:hash
                               received:onBytes
                                  error:&oneError];
                    }
                    if (self.cancelRequested) return;
                    if (data == nil) {
                        oneError = oneError ?: [NSString stringWithFormat:@"资源下载失败：%@", hash];
                    }

                    [state lock];
                    [inFlight removeObjectForKey:hash];
                    if (oneError) {
                        if (!assetError) assetError = oneError;
                    } else if (!assetError) {
                        done++;
                        transferred += data.length;
                        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                        if (now - lastUpdate >= 0.12 || done == sizes.count) {
                            lastUpdate = now;
                            reportAssets(now);
                        }
                    }
                    [state unlock];
                }
            }];
        }
        [assetQueue waitUntilAllOperationsAreFinished];
        if (self.cancelRequested) { finish(@"下载已取消"); return; }
        if (assetError) { finish(assetError); return; }

        dispatch_sync(dispatch_get_main_queue(), ^{ self.cancellable = NO; });
        if (self.cancelRequested) { finish(@"下载已取消"); return; }

        // Every table is generated from the player's own client.jar, so the
        // app ships no Mojang-derived data.
        report(@"生成并组装游戏资源…", 0.90);
        NSString *destination = out;
        out = [out stringByAppendingString:@".preparing"];
        NSFileManager *files = NSFileManager.defaultManager;
        NSError *cleanupError = nil;
        if ([files fileExistsAtPath:out] && ![files removeItemAtPath:out error:&cleanupError]) {
            finish(cleanupError.localizedDescription);
            return;
        }
        NCLRCreateDirectory([out stringByDeletingLastPathComponent]);
        const char *message = horizon_ios_assemble_from_jar(jarPath.UTF8String,
                                                           indexPath.UTF8String,
                                                           objects.UTF8String,
                                                           out.UTF8String);
        if (message != NULL) {
            finish([NSString stringWithUTF8String:message]);
            return;
        }
        // hzr-device assembles models/data but not the optional 360 MB sound
        // store; copy the official sounds into the finished tree as well.
        report(@"复制原版音效…", 0.96);
        NSString *soundRoot = [out stringByAppendingPathComponent:@"assets/minecraft"];
        for (NSString *name in names) {
            NSString *dest = nil;
            if ([name isEqualToString:@"minecraft/sounds.json"]) {
                dest = [soundRoot stringByAppendingPathComponent:@"sounds.json"];
            } else if ([name hasPrefix:@"minecraft/sounds/"]) {
                dest = [soundRoot stringByAppendingPathComponent:
                        [name substringFromIndex:@"minecraft/".length]];
            } else {
                continue;
            }
            NCLRCreateDirectory([dest stringByDeletingLastPathComponent]);
            if ([[NSFileManager defaultManager] fileExistsAtPath:dest]) continue;
            NSString *hash = objectsMap[name][@"hash"];
            NSString *source = [[objects stringByAppendingPathComponent:[hash substringToIndex:2]]
                                stringByAppendingPathComponent:hash];
            NSError *copyError = nil;
            if (![[NSFileManager defaultManager] copyItemAtPath:source toPath:dest error:&copyError]) {
                finish(copyError.localizedDescription);
                return;
            }
        }
        if (![[NSFileManager defaultManager] fileExistsAtPath:
                [out stringByAppendingPathComponent:@"horizon-resources.json"]]) {
            finish(@"组装完成但资源清单不存在");
            return;
        }
        if (![files fileExistsAtPath:[soundRoot stringByAppendingPathComponent:@"sounds.json"]] ||
            ![files fileExistsAtPath:[soundRoot stringByAppendingPathComponent:@"sounds"]]) {
            finish(@"原版音效资源缺失，无法完成安装");
            return;
        }
        NSError *publishError = nil;
        if ([files fileExistsAtPath:destination] &&
            ![files removeItemAtPath:destination error:&publishError]) {
            finish(publishError.localizedDescription);
            return;
        }
        if (![files moveItemAtPath:out toPath:destination error:&publishError]) {
            finish(publishError.localizedDescription);
            return;
        }
        finish(nil);
    });
}

@end

static CGFloat NCLRSmoothstep(CGFloat x) {
    x = MAX(0.0, MIN(1.0, x));
    return x * x * (3.0 - 2.0 * x);
}

static CIContext *NCLRTransitionCIContext(void) {
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        context = [CIContext contextWithOptions:@{
            kCIContextUseSoftwareRenderer : @NO,
        }];
    });
    return context;
}

@interface NCLRPageTransitionCoordinator : NSObject
@property (nonatomic, weak) UIView *containerView;
@property (nonatomic, strong) UIImageView *snapshotView;
@property (nonatomic, strong) UIImage *sourceImage;
@property (nonatomic, strong) CIImage *sourceCIImage;
@property (nonatomic, strong) CIContext *context;
@property (nonatomic, strong) CIFilter *clampFilter;
@property (nonatomic, strong) CIFilter *blurFilter;
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, assign) CFTimeInterval startedAt;
@property (nonatomic, assign) NSInteger direction;
@property (nonatomic, assign) BOOL active;
- (instancetype)initWithContainerView:(UIView *)containerView;
- (UIImage *)captureSnapshotFromView:(UIView *)rootView;
- (BOOL)installSnapshot:(UIImage *)image;
- (void)startBlur;
- (void)cancel;
- (void)updateSnapshotFrame;
@end

@implementation NCLRPageTransitionCoordinator

- (instancetype)initWithContainerView:(UIView *)containerView {
    self = [super init];
    if (self) {
        _containerView = containerView;
        _context = NCLRTransitionCIContext();
    }
    return self;
}

- (UIImage *)captureSnapshotFromView:(UIView *)rootView {
    UIView *container = self.containerView;
    if (rootView == nil || container == nil || container.bounds.size.width <= 0.0 ||
        container.bounds.size.height <= 0.0) {
        return nil;
    }
    [rootView layoutIfNeeded];
    CGRect rect = [container convertRect:container.bounds toView:rootView];
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:container.bounds.size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rendererContext) {
        CGContextRef context = rendererContext.CGContext;
        CGContextSaveGState(context);
        CGContextTranslateCTM(context, -CGRectGetMinX(rect), -CGRectGetMinY(rect));
        [rootView drawViewHierarchyInRect:rootView.bounds afterScreenUpdates:NO];
        CGContextRestoreGState(context);
    }];
}

- (BOOL)installSnapshot:(UIImage *)image {
    UIView *container = self.containerView;
    if (container == nil || image.CGImage == nil || self.context == nil) {
        return NO;
    }
    CIFilter *clamp = [CIFilter filterWithName:@"CIAffineClamp"];
    CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
    CIImage *source = [CIImage imageWithCGImage:image.CGImage];
    if (clamp == nil || blur == nil || source == nil) {
        return NO;
    }

    self.sourceImage = image;
    self.sourceCIImage = source;
    self.clampFilter = clamp;
    self.blurFilter = blur;
    self.snapshotView = [[UIImageView alloc] initWithImage:image];
    self.snapshotView.userInteractionEnabled = NO;
    self.snapshotView.contentMode = UIViewContentModeScaleToFill;
    self.snapshotView.clipsToBounds = YES;
    self.snapshotView.translatesAutoresizingMaskIntoConstraints = YES;
    self.snapshotView.frame = container.bounds;
    self.snapshotView.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                          UIViewAutoresizingFlexibleHeight;
    [container addSubview:self.snapshotView];
    self.active = YES;
    return YES;
}

- (void)startBlur {
    if (!self.active || self.snapshotView == nil || self.sourceCIImage == nil) {
        return;
    }
    self.startedAt = CACurrentMediaTime();
    self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(displayLinkTick:)];
    if (@available(iOS 10.0, *)) {
        self.displayLink.preferredFramesPerSecond = 60;
    }
    [self.displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)displayLinkTick:(CADisplayLink *)displayLink {
    if (!self.active || self.snapshotView == nil || self.containerView == nil) {
        [self cancel];
        return;
    }
    CGFloat progress = (CGFloat)((CACurrentMediaTime() - self.startedAt) / 0.216);
    progress = MAX(0.0, MIN(1.0, progress));
    CGFloat radius = 0.0;
    if (progress <= 0.45) {
        radius = 16.0 * NCLRSmoothstep(progress / 0.45);
    } else {
        radius = 16.0 * (1.0 - NCLRSmoothstep((progress - 0.45) / 0.55));
    }
    CGFloat alpha = progress <= 0.28
        ? 1.0
        : 1.0 - NCLRSmoothstep((progress - 0.28) / 0.72);
    CGFloat drift = 22.0 * progress * (self.direction >= 0 ? -1.0 : 1.0);
    CGFloat height = MAX(CGRectGetHeight(self.containerView.bounds), 1.0);
    CGFloat verticalScale = 1.0 + (44.0 * progress / height);
    CGAffineTransform scale = CGAffineTransformMakeScale(1.0, verticalScale);
    self.snapshotView.transform = CGAffineTransformConcat(CGAffineTransformMakeTranslation(0.0, drift), scale);
    self.snapshotView.alpha = alpha;

    BOOL rendered = YES;
    if (radius < 0.05) {
        self.snapshotView.image = self.sourceImage;
        self.snapshotView.layer.contents = nil;
    } else {
        [self.clampFilter setValue:self.sourceCIImage forKey:kCIInputImageKey];
        [self.clampFilter setValue:[NSValue valueWithCGAffineTransform:CGAffineTransformIdentity]
                            forKey:kCIInputTransformKey];
        CIImage *clamped = self.clampFilter.outputImage;
        [self.blurFilter setValue:clamped forKey:kCIInputImageKey];
        [self.blurFilter setValue:@(radius) forKey:kCIInputRadiusKey];
        CIImage *blurred = self.blurFilter.outputImage;
        CGImageRef renderedImage = blurred == nil
            ? NULL
            : [self.context createCGImage:blurred fromRect:self.sourceCIImage.extent];
        if (renderedImage == NULL) {
            rendered = NO;
        } else {
            self.snapshotView.image = nil;
            self.snapshotView.layer.contents = (__bridge id)renderedImage;
            CGImageRelease(renderedImage);
        }
    }
    if (!rendered || progress >= 1.0) {
        [self cancel];
    }
}

- (void)updateSnapshotFrame {
    if (self.snapshotView != nil && self.containerView != nil) {
        self.snapshotView.frame = self.containerView.bounds;
    }
}

- (void)cancel {
    [self.displayLink invalidate];
    self.displayLink = nil;
    self.active = NO;
    self.snapshotView.layer.contents = nil;
    [self.snapshotView removeFromSuperview];
    self.snapshotView = nil;
    self.sourceImage = nil;
    self.sourceCIImage = nil;
    self.clampFilter = nil;
    self.blurFilter = nil;
}

- (void)dealloc {
    [self.displayLink invalidate];
}
@end

@interface NCLRRootController : UIViewController
@property (nonatomic, strong) UIView *sidebar;
@property (nonatomic, strong) NCLRSidebarController *sidebarController;
@property (nonatomic, strong) UIView *content;
@property (nonatomic, assign) NSInteger page;
@property (nonatomic, assign) NSInteger initialPage;
@property (nonatomic, strong) NCLRPageTransitionCoordinator *pageTransitionCoordinator;
@property (nonatomic, strong) UIViewController *currentPageController;
@property (nonatomic, strong) UIViewController *outgoingPageController;
@property (nonatomic, assign) NSUInteger transitionGeneration;
@property (nonatomic, assign) BOOL hasDisplayedPage;
@property (nonatomic, assign) BOOL transitionInFlight;
@end

@implementation NCLRRootController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = NCLRCanvas();

    self.sidebar = [[UIView alloc] init];
    self.sidebar.translatesAutoresizingMaskIntoConstraints = NO;
    self.sidebar.backgroundColor = NCLRCanvas();
    self.sidebar.clipsToBounds = YES;
    [self.view addSubview:self.sidebar];

    self.content = [[UIView alloc] init];
    self.content.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.content];
    [NSLayoutConstraint activateConstraints:@[
        [self.sidebar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.sidebar.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.sidebar.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.sidebar.widthAnchor constraintEqualToConstant:228.0],
        [self.content.leadingAnchor constraintEqualToAnchor:self.sidebar.trailingAnchor],
        [self.content.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.content.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [self.content.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    __weak typeof(self) weakSelf = self;
    self.sidebarController = [[NCLRSidebarController alloc]
        initWithCanvasColor:NCLRCanvas()
        selectionColor:NCLRSidebarSelectionColor()
        selectedForegroundColor:NCLRSidebarSelectedForeground()
        foregroundColor:NCLRSidebarUnselectedForeground()
        accentColor:NCLRAccent()
        selectionHandler:^(NSInteger page) {
            [weakSelf showPage:page];
        }];
    [self addChildViewController:self.sidebarController];
    UIView *sidebarView = self.sidebarController.view;
    sidebarView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.sidebar addSubview:sidebarView];
    [NSLayoutConstraint activateConstraints:@[
        [sidebarView.leadingAnchor constraintEqualToAnchor:self.sidebar.leadingAnchor],
        [sidebarView.trailingAnchor constraintEqualToAnchor:self.sidebar.trailingAnchor],
        [sidebarView.topAnchor constraintEqualToAnchor:self.sidebar.topAnchor],
        [sidebarView.bottomAnchor constraintEqualToAnchor:self.sidebar.bottomAnchor],
    ]];
    [self.sidebarController didMoveToParentViewController:self];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(refreshAccount)
                                                 name:NCLRAvatarUpdatedNotification
                                               object:nil];
    self.pageTransitionCoordinator = [[NCLRPageTransitionCoordinator alloc]
        initWithContainerView:self.content];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(cancelPageTransitionNotification:)
                                                 name:UIApplicationDidEnterBackgroundNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(cancelPageTransitionNotification:)
                                                 name:UIAccessibilityReduceMotionStatusDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(pageBlurPreferenceChanged:)
                                                 name:NCLRPageTransitionBlurPreferenceChangedNotification
                                               object:nil];
    [self showPage:self.initialPage];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.pageTransitionCoordinator cancel];
}

- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    if (self.transitionInFlight) {
        [self cancelPageTransition];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self.pageTransitionCoordinator updateSnapshotFrame];
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [self cancelPageTransition];
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
}

- (void)viewWillDisappear:(BOOL)animated {
    [self cancelPageTransition];
    [super viewWillDisappear:animated];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection != nil &&
        self.traitCollection.userInterfaceStyle != previousTraitCollection.userInterfaceStyle) {
        [self cancelPageTransition];
        if (NCLRThemeModeValue == NCLRThemeModeSystem && self.view.window.rootViewController == self) {
            NCLRThemeResolveFromTraitCollection(self.traitCollection);
            NSInteger page = self.page;
            NCLRRootController *root = [[NCLRRootController alloc] init];
            root.initialPage = page;
            self.view.window.rootViewController = root;
        }
    }
}

- (void)showPage:(NSInteger)page {
    if (self.hasDisplayedPage && page == self.page) {
        return;
    }
    [self transitionToPage:page forceReload:NO];
}

- (void)reloadCurrentPage {
    [self transitionToPage:self.page forceReload:YES];
}

- (void)updateNavigationSelectionForPage:(NSInteger)page animated:(BOOL)animated {
    [self.sidebarController setSelectedPage:page animated:animated];
}

- (void)detachController:(UIViewController *)controller {
    if (controller == nil || controller.parentViewController != self) {
        return;
    }
    [controller willMoveToParentViewController:nil];
    [controller.view removeFromSuperview];
    [controller removeFromParentViewController];
}

- (void)cancelPageTransition {
    self.transitionGeneration += 1;
    self.transitionInFlight = NO;
    [self.pageTransitionCoordinator cancel];
    [self.currentPageController.view.layer removeAllAnimations];
    self.currentPageController.view.alpha = 1.0;
    self.currentPageController.view.transform = CGAffineTransformIdentity;
    [self detachController:self.outgoingPageController];
    self.outgoingPageController = nil;
}

- (void)cancelPageTransitionNotification:(NSNotification *)notification {
    [self cancelPageTransition];
}

- (void)pageBlurPreferenceChanged:(NSNotification *)notification {
    if (self.transitionInFlight) {
        [self cancelPageTransition];
    }
}

- (UIViewController *)controllerForPage:(NSInteger)page {
    UIViewController *controller = nil;
    // 侧栏只留 主页 / 版本 / 设置，账号页挂在左下角头像按钮上（索引 3）。
    switch (page) {
        case 1: controller = [[NCLRVersionsController alloc] init]; break;
        case 2: controller = [[NCLRSettingsController alloc] init]; break;
        case 3: controller = [[NCLRAccountController alloc] init]; break;
        default: controller = [[NCLRHomeController alloc] init]; break;
    }
    return controller;
}

- (void)transitionToPage:(NSInteger)page forceReload:(BOOL)forceReload {
    NSInteger previousPage = self.page;
    BOOL firstPage = !self.hasDisplayedPage;
    BOOL reducedMotion = UIAccessibilityIsReduceMotionEnabled();
    BOOL animated = !firstPage && !forceReload;
    NSInteger direction = page >= previousPage ? 1 : -1;

    self.page = page;
    [self updateNavigationSelectionForPage:page animated:animated];
    [self cancelPageTransition];

    UIViewController *oldController = self.currentPageController;
    BOOL useBlur = animated && !reducedMotion && NCLRPageTransitionBlurEnabled();
    UIImage *snapshot = useBlur
        ? [self.pageTransitionCoordinator captureSnapshotFromView:self.view]
        : nil;
    if (snapshot == nil || ![self.pageTransitionCoordinator installSnapshot:snapshot]) {
        useBlur = NO;
        [self.pageTransitionCoordinator cancel];
    }

    if (oldController != nil && (firstPage || forceReload || useBlur)) {
        [self detachController:oldController];
    }

    UIViewController *controller = [self controllerForPage:page];
    if ([controller isKindOfClass:[NCLRPageController class]]) {
        __weak typeof(self) weakSelf = self;
        ((NCLRPageController *)controller).onDataChanged = ^{
            [weakSelf reloadCurrentPage];
        };
    }
    [self addChildViewController:controller];
    controller.view.translatesAutoresizingMaskIntoConstraints = NO;
    [self.content addSubview:controller.view];
    [NSLayoutConstraint activateConstraints:@[
        [controller.view.leadingAnchor constraintEqualToAnchor:self.content.leadingAnchor],
        [controller.view.trailingAnchor constraintEqualToAnchor:self.content.trailingAnchor],
        [controller.view.topAnchor constraintEqualToAnchor:self.content.topAnchor],
        [controller.view.bottomAnchor constraintEqualToAnchor:self.content.bottomAnchor],
    ]];
    [controller didMoveToParentViewController:self];

    self.outgoingPageController = oldController;
    self.currentPageController = controller;
    self.hasDisplayedPage = YES;
    if (!animated) {
        controller.view.alpha = 1.0;
        controller.view.transform = CGAffineTransformIdentity;
        [self detachController:self.outgoingPageController];
        self.outgoingPageController = nil;
        [self refreshAccount];
        return;
    }

    CGFloat enterOffset = reducedMotion ? 12.0 : 46.0;
    CGFloat enterDuration = reducedMotion ? 0.192 : 0.336;
    controller.view.alpha = 0.0;
    controller.view.transform = CGAffineTransformMakeTranslation(0.0,
                                                                  enterOffset * direction);

    NSUInteger generation = self.transitionGeneration;
    if (useBlur) {
        self.pageTransitionCoordinator.direction = direction;
        [self.pageTransitionCoordinator startBlur];
    } else if (oldController != nil) {
        CGFloat exitOffset = reducedMotion ? 8.0 : 16.0;
        oldController.view.alpha = 1.0;
        oldController.view.transform = CGAffineTransformIdentity;
        [UIView animateWithDuration:(reducedMotion ? 0.064 : 0.096)
                              delay:0.0
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction |
                                    UIViewAnimationOptionCurveEaseIn
                         animations:^{
            oldController.view.alpha = 0.0;
            oldController.view.transform = CGAffineTransformMakeTranslation(0.0,
                                                                              -exitOffset * direction);
        } completion:^(BOOL finished) {
            if (self.transitionGeneration == generation &&
                self.outgoingPageController == oldController) {
                [self detachController:oldController];
                self.outgoingPageController = nil;
            }
        }];
    }

    self.transitionInFlight = YES;
    [UIView animateWithDuration:enterDuration
                          delay:useBlur || reducedMotion ? 0.0 : 0.072
         usingSpringWithDamping:reducedMotion ? 1.0 : 0.82
          initialSpringVelocity:reducedMotion ? 0.0 : 0.5
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction |
                                UIViewAnimationOptionCurveEaseInOut
                    animations:^{
        controller.view.alpha = 1.0;
        controller.view.transform = CGAffineTransformIdentity;
    } completion:^(BOOL finished) {
        if (self.transitionGeneration == generation &&
            self.currentPageController == controller) {
            controller.view.alpha = 1.0;
            controller.view.transform = CGAffineTransformIdentity;
            self.transitionInFlight = NO;
            [self detachController:self.outgoingPageController];
            self.outgoingPageController = nil;
        }
    }];
}

- (void)refreshAccount {
    NCLRAuth *auth = NCLRAuth.shared;
    BOOL premium = auth.token.length > 0;
    NSString *name = premium ? (auth.name.length ? auth.name : @"正版用户") : @"未登录";
    [self.sidebarController updateAccountWithName:name
                                          detail:(premium ? @"Microsoft 正版" : @"未登录")
                                       avatarURL:auth.avatarURL];
}
@end

#pragma mark - App

// iOS shows its local-network prompt the first time an app touches the LAN.
// A short Bonjour browse at startup asks it once, before the player tries to
// join a LAN world (iOS has no cellular permission prompt; cellular data is
// used automatically when there is no Wi-Fi).
@interface NCLRLocalNetworkPermission : NSObject <NSNetServiceBrowserDelegate>
@property (nonatomic, strong) NSNetServiceBrowser *browser;
+ (instancetype)shared;
- (void)askOnFirstLaunch;
@end

@implementation NCLRLocalNetworkPermission
+ (instancetype)shared {
    static NCLRLocalNetworkPermission *permission;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ permission = [[NCLRLocalNetworkPermission alloc] init]; });
    return permission;
}

- (void)askOnFirstLaunch {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:@"NCLRLocalNetworkAsked"]) return;
    [defaults setBool:YES forKey:@"NCLRLocalNetworkAsked"];
    self.browser = [NSNetServiceBrowser new];
    self.browser.delegate = self;
    [self.browser searchForServicesOfType:@"_minecraft._tcp" inDomain:@"local."];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf.browser stop];
        weakSelf.browser = nil;
    });
}
@end

@interface NCLRSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

// The first launch asks for local-network access with a Bonjour browse. A
// short request to the project host there also makes the app open a real
// network path immediately, so the wireless-data prompt lands on the launcher
// instead of in the middle of the first resource download.
static void NCLRWarmUpNetwork(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:@"NCLRNetworkWarmupDone"]) return;
    [defaults setBool:YES forKey:@"NCLRNetworkWarmupDone"];
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 3.0;
    config.timeoutIntervalForResource = 3.0;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:@"https://api.mcfhm.cn/api/config"]
                                             cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                         timeoutInterval:3.0];
    [[session dataTaskWithRequest:request
               completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        (void)data; (void)response; (void)error;
        [session finishTasksAndInvalidate];
    }] resume];
}

@implementation NCLRSceneDelegate
- (void)scene:(UIScene *)scene
    willConnectToSession:(UISceneSession *)session
                 options:(UISceneConnectionOptions *)connectionOptions {
    if (![scene isKindOfClass:[UIWindowScene class]]) {
        return;
    }
    NCLRLog(@"scene connected");
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    NCLRThemeLoad();
    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    self.window.overrideUserInterfaceStyle = NCLRThemeOverrideStyle();
    NCLRThemeResolveFromTraitCollection(self.window.traitCollection);
    self.window.rootViewController = [[NCLRRootController alloc] init];
    self.window.windowLevel = UIWindowLevelNormal;
    [self.window makeKeyAndVisible];
    dispatch_async(dispatch_get_main_queue(), ^{
        NCLRWarmUpNetwork();
        [[NCLRLocalNetworkPermission shared] askOnFirstLaunch];
    });
}
@end

@interface NCLRAppDelegate : UIResponder <UIApplicationDelegate>
@end

static UIWindow *NCLRIMEKeyWindow(void) {
    UIWindow *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || window.alpha < 0.01) continue;
            if (window.isKeyWindow) return window;
            if (!fallback) fallback = window;
        }
    }
    return fallback;
}

// The shell owns the text-input responder while the game wants the keyboard.
// Winit's view only implements UIKeyInput, which cannot compose Chinese; a real
// UITextView can, and its committed text goes to the game as WindowEvent::Ime.
@interface NCLRTextInput : NSObject <UITextViewDelegate>
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, copy) NSString *lastText;
+ (instancetype)shared;
- (void)begin;
- (void)end;
@end

@implementation NCLRTextInput
+ (instancetype)shared {
    static NCLRTextInput *input;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ input = [[NCLRTextInput alloc] init]; });
    return input;
}

- (void)begin {
    UIWindow *window = NCLRIMEKeyWindow();
    if (!window) return;
    if (!self.textView) {
        UITextView *view = [[UITextView alloc] initWithFrame:
            CGRectMake(0.0, window.bounds.size.height - 1.0, 1.0, 1.0)];
        view.backgroundColor = UIColor.clearColor;
        view.tintColor = UIColor.clearColor;
        view.alpha = 0.02;
        view.keyboardType = UIKeyboardTypeDefault;
        view.autocorrectionType = UITextAutocorrectionTypeNo;
        view.autocapitalizationType = UITextAutocapitalizationTypeNone;
        view.spellCheckingType = UITextSpellCheckingTypeNo;
        view.delegate = self;
        self.textView = view;
    }
    self.textView.text = @"";
    self.lastText = @"";
    [window addSubview:self.textView];
    [self.textView becomeFirstResponder];
}

- (void)end {
    [self.textView resignFirstResponder];
    [self.textView removeFromSuperview];
    self.textView.text = @"";
    self.lastText = @"";
}

- (void)textViewDidChange:(UITextView *)textView {
    // While a Chinese keyboard composes, the text view holds marked (pinyin)
    // text; only the committed string is text the game should receive.
    if (textView.markedTextRange != nil) return;
    [self flushText:textView.text ?: @""];
}

- (void)flushText:(NSString *)text {
    NSString *previous = self.lastText ?: @"";
    if ([text isEqualToString:previous]) return;
    self.lastText = text;
    if (text.length > previous.length && [text hasPrefix:previous]) {
        [self commit:[text substringFromIndex:previous.length]];
        return;
    }
    if (text.length < previous.length && [previous hasPrefix:text]) {
        for (NSUInteger index = 0; index < previous.length - text.length; index++) {
            [self backspace];
        }
        return;
    }
    NSUInteger prefix = 0;
    NSUInteger limit = MIN(text.length, previous.length);
    while (prefix < limit && [text characterAtIndex:prefix] == [previous characterAtIndex:prefix]) {
        prefix++;
    }
    // 走到这里说明不是「末尾追加」也不是「末尾删除」：光标停在中间改了字，
    // 或者全选后重新输入。先退掉分歧点之后的旧字符，再提交新尾巴，否则
    // 游戏里会看到旧内容后面又接了一段（"abc" 改成 "xyz" 会变成 "abcxyz"）。
    for (NSUInteger index = prefix; index < previous.length; index++) {
        [self backspace];
    }
    NSString *tail = [text substringFromIndex:prefix];
    if (tail.length > 0) {
        [self commit:tail];
    }
}

- (BOOL)textView:(UITextView *)textView
    shouldChangeTextInRange:(NSRange)range
            replacementText:(NSString *)text {
    if ([text isEqualToString:@"\n"]) {
        horizon_ios_hardware_key(0x28, 1, 0, 0);
        horizon_ios_hardware_key(0x28, 0, 0, 0);
        return NO;
    }
    return YES;
}

- (void)commit:(NSString *)text {
    if (text.length == 0) return;
    horizon_ios_text_commit(text.UTF8String);
}

- (void)backspace {
    horizon_ios_hardware_key(0x2A, 1, 0, 0);
    horizon_ios_hardware_key(0x2A, 0, 0, 0);
}
@end

static void NCLRTextInputBeginHook(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ [[NCLRTextInput shared] begin]; });
}

static void NCLRTextInputEndHook(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ [[NCLRTextInput shared] end]; });
}

@implementation NCLRAppDelegate
- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    // Reconnect the background download session a previous launch left, so its
    // delegate hears about the files it finished while the app was away.
    (void)[NCLRBackgroundDownloads shared];
    NCLRInstallCrashHandlers();
    // 游戏资源、Java 运行时和存档都在 Documents 下；不排除会被 iCloud 整包备份。
    NSURL *documents = [NSURL fileURLWithPath:NCLRDocuments() isDirectory:YES];
    [documents setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    NCLRLog(@"launch iOS %@ model %@", UIDevice.currentDevice.systemVersion,
            UIDevice.currentDevice.model);
    horizon_ios_set_text_input_hooks(NCLRTextInputBeginHook, NCLRTextInputEndHook);
    return YES;
}

- (void)applicationDidEnterBackground:(UIApplication *)application {
    [[NCLRTextInput shared] end];
}

- (void)application:(UIApplication *)application
    handleEventsForBackgroundURLSession:(NSString *)identifier
    completionHandler:(void (^)(void))completionHandler {
    if ([identifier isEqualToString:NCLRBackgroundSessionIdentifier]) {
        [[NCLRBackgroundDownloads shared] handleEventsForBackgroundURLSession:completionHandler];
    } else {
        completionHandler();
    }
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        // The launcher owns UIApplicationMain. The engine is started later,
        // from launchTapped, through patched winit's late-start path.
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([NCLRAppDelegate class]));
    }
}