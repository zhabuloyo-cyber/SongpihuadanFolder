//
//  怂皮花蛋的文件夹 - 自定义文件夹背景
//  作者: 怂皮花蛋
//
//  功能（对应设置面板）：
//    1. 启用自定义背景（Enabled）
//    2. 暗化遮罩（DimAlpha，0 为不压暗）
//    3. 背景素材文件夹 /var/mobile/Library/FolderBackground/
//       - 支持 jpg/jpeg/png/heic/gif 图片（GIF 动态播放）与 mp4/mov/m4v 视频
//       - 面板预览点选后通过 FBCFG_V1:{json} 下发，即时生效
//       - 清除当前背景 / 打开素材文件夹（Filza）/ 查看当前配置 / 素材列表
//    4. 视频背景声音（SoundEnabled）：打开文件夹发声，关闭文件夹立即静音；
//       关闭开关则始终静音。图片和默认背景没有声音。
//    5. 维护：查看当前配置、立即刷新文件夹、恢复全部默认
//
//  Hook 点（iOS 16.2 SpringBoard 实测类表）：
//    SBFloatyFolderView                      setBackgroundAlpha:  → 隐藏系统毛玻璃
//    SBFloatyFolderBackgroundClipView        layoutSubviews       → 插入自定义背景层（自带圆角裁剪）
//    SBFolderController                      folderControllerWillOpen: / folderControllerWillClose:
//                                                                 → 控制视频声音与播放生命周期
//    SBFloatyFolderView                      setHidden:           → 兜底静音
//
//  配置优先级：剪贴板 FBCFG_V1:{json} > 本地缓存 > plist > 默认值
//  改完配置发 Darwin 通知 com.songpihuadan.folderbg.changed 即可实时刷新，无需 respring
//

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>
#import <notify.h>

#define FBLog(fmt, ...) NSLog((@"[怂皮花蛋/文件夹] " fmt), ##__VA_ARGS__)

static NSString * const kFBPrefix       = @"FBCFG_V1:";
static NSString * const kFBNotifyBase   = @"com.songpihuadan.folderbg";
static NSString * const kFBPlistPath    = @"/var/mobile/Library/Preferences/com.songpihuadan.folderbg.plist";
static NSString * const kFBPlistPathAlt = @"/var/mobile/Library/Preferences/com.songpihuadan.folder.plist";
static NSString * const kFBMaterialDir  = @"/var/mobile/Library/FolderBackground/";
static NSString * const kFBDefaultImage = @"/var/mobile/Library/FolderBackground/bg.png";
static NSString * const kFBStatusPath   = @"/var/mobile/Library/FolderBackground/folderbg_status.json";

static NSInteger const kFBBGTag  = 0x46424731; // 'FBG1' 自定义背景容器
static NSInteger const kFBIVTag  = 0x46424732; // 'FBG2' 图片层
static NSInteger const kFBDimTag = 0x46424733; // 'FBG3' 暗化遮罩

static BOOL const kFBDefaultEnabled      = YES;
static CGFloat const kFBDefaultDim       = 0.18f;
static BOOL const kFBDefaultSoundEnabled = YES;

@interface SBFloatyFolderView : UIView
- (void)setBackgroundAlpha:(CGFloat)alpha;
@end

@interface SBFloatyFolderBackgroundClipView : UIView
- (UIView *)backgroundView;
- (CGFloat)cornerRadius;
@end

@interface SBFolderController : UIViewController
- (void)folderControllerWillOpen:(id)arg1;
- (void)folderControllerWillClose:(id)arg1;
@end

static void FBRefreshVisible(void);

#pragma mark - 素材工具

static NSSet<NSString *> * FBImageExts(void) {
    static NSSet *exts = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = [NSSet setWithArray:@[@"jpg", @"jpeg", @"png", @"heic", @"heif", @"gif"]];
    });
    return exts;
}

static NSSet<NSString *> * FBVideoExts(void) {
    static NSSet *exts = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = [NSSet setWithArray:@[@"mp4", @"mov", @"m4v"]];
    });
    return exts;
}

static BOOL FBIsVideoPath(NSString *path) {
    return [FBVideoExts() containsObject:path.pathExtension.lowercaseString];
}

static BOOL FBIsGIFPath(NSString *path) {
    return [path.pathExtension.lowercaseString isEqualToString:@"gif"];
}

static BOOL FBIsSupportedAsset(NSString *name) {
    NSString *ext = name.pathExtension.lowercaseString;
    return [FBImageExts() containsObject:ext] || [FBVideoExts() containsObject:ext];
}

// 列出素材目录中所有支持的图片/视频（按名称排序，忽略隐藏文件与子目录）
static NSArray<NSString *> * FBListAssets(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *items = [fm contentsOfDirectoryAtPath:kFBMaterialDir error:nil] ?: @[];
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *name in items) {
        if ([name hasPrefix:@"."] || !FBIsSupportedAsset(name)) continue;
        NSString *full = [kFBMaterialDir stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && !isDir) {
            [result addObject:name];
        }
    }
    [result sortUsingSelector:@selector(localizedStandardCompare:)];
    return result;
}

// 用 ImageIO 解码动态 GIF
static UIImage * FBAnimatedGIFAtPath(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;

    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return nil;

    size_t count = CGImageSourceGetCount(src);
    NSMutableArray<UIImage *> *frames = [NSMutableArray arrayWithCapacity:count];
    NSTimeInterval total = 0.0;

    for (size_t i = 0; i < count; i++) {
        CGImageRef cg = CGImageSourceCreateImageAtIndex(src, i, NULL);
        if (!cg) continue;
        [frames addObject:[UIImage imageWithCGImage:cg]];
        CGImageRelease(cg);

        NSDictionary *props = (__bridge_transfer NSDictionary *)CGImageSourceCopyPropertiesAtIndex(src, i, NULL);
        NSDictionary *gifProps = props[(__bridge NSString *)kCGImagePropertyGIFDictionary];
        NSNumber *delay = gifProps[(__bridge NSString *)kCGImagePropertyGIFUnclampedDelayTime];
        if (!delay || delay.doubleValue <= 0.0) {
            delay = gifProps[(__bridge NSString *)kCGImagePropertyGIFDelayTime];
        }
        total += (delay && delay.doubleValue > 0.0) ? delay.doubleValue : 0.1;
    }
    CFRelease(src);

    if (frames.count == 0) return nil;
    return [UIImage animatedImageWithImages:frames duration:MAX(total, 0.1)];
}

#pragma mark - 配置状态

@interface FBState : NSObject
@property (nonatomic) BOOL enabled;
@property (nonatomic) CGFloat dim;
@property (nonatomic) BOOL soundEnabled;
@property (nonatomic, copy) NSString *selectedFile;
@property (nonatomic, copy) NSString *selectedPath;
@property (nonatomic, copy) NSString *imagePath;
@property (nonatomic, copy) NSString *videoPath;
@property (nonatomic, strong) UIImage *clipboardImage;
@property (nonatomic, copy) NSString *loadedVideoPath;
@property (nonatomic, strong) AVQueuePlayer *player;
@property (nonatomic, strong) AVPlayerLooper *looper;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic) BOOL folderOpen;
+ (instancetype)shared;
- (void)reload;
- (void)resetDefaults;
- (void)clearSelection;
- (void)handleCommand:(NSString *)cmd;
- (void)cmdRefresh;
- (NSDictionary *)statusDictionary;
- (void)writeStatus;
- (UIImage *)currentImage;
- (void)applyToView:(UIView *)host;
- (void)syncVideoPlayback;
- (void)stopVideoPlayback;
@end

static NSString * FBCachePath(void) {
    NSArray *p = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *dir = p.firstObject ?: NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:@"fb_folderbg_cfg.json"];
}

static NSString * FBResolveSelection(NSString *value) {
    if (value.length == 0) return nil;
    if ([value containsString:@"/"]) return value;
    return [kFBMaterialDir stringByAppendingPathComponent:value];
}

static NSString * FBNotification(NSString *suffix) {
    return [kFBNotifyBase stringByAppendingPathComponent:suffix];
}

@implementation FBState

+ (instancetype)shared {
    static FBState *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [FBState new];
        s.folderOpen = NO;
        [s reload];
    });
    return s;
}

- (void)resetDefaults {
    [[NSFileManager defaultManager] removeItemAtPath:FBCachePath() error:nil];
    self.enabled = kFBDefaultEnabled;
    self.dim = kFBDefaultDim;
    self.soundEnabled = kFBDefaultSoundEnabled;
    self.selectedFile = nil;
    self.selectedPath = nil;
    self.imagePath = kFBDefaultImage;
    self.videoPath = nil;
    self.clipboardImage = nil;
    [self stopVideoPlayback];
    FBLog(@"reset to defaults");
}

- (void)clearSelection {
    self.selectedFile = nil;
    self.selectedPath = nil;
    self.clipboardImage = nil;
    self.imagePath = kFBDefaultImage;
    self.videoPath = nil;
    [self stopVideoPlayback];

    // 同步移除缓存中的选择项，但保留 Enabled / DimAlpha / SoundEnabled
    NSData *cached = [NSData dataWithContentsOfFile:FBCachePath()];
    NSMutableDictionary *c = cached ? [[NSJSONSerialization JSONObjectWithData:cached options:0 error:nil] mutableCopy] : nil;
    if ([c isKindOfClass:[NSMutableDictionary class]]) {
        [c removeObjectsForKeys:@[@"SelectedFile", @"SelectedPath", @"ImagePath", @"VideoPath", @"ImageB64", @"ClearBackground"]];
        NSData *out = [NSJSONSerialization dataWithJSONObject:c options:0 error:nil];
        [out writeToFile:FBCachePath() atomically:YES];
    }
    FBLog(@"selection cleared");
}

- (void)reload {
    NSDictionary *cfg = nil;
    NSString *command = nil;
    BOOL explicitClear = NO;

    // 1) 剪贴板通道（面板下发配置或维护命令）
    NSString *raw = [UIPasteboard generalPasteboard].string;
    if ([raw hasPrefix:kFBPrefix]) {
        NSData *d = [[raw substringFromIndex:kFBPrefix.length] dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *c = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        if ([c isKindOfClass:[NSDictionary class]]) {
            command = [c[@"Action"] isKindOfClass:[NSString class]] ? c[@"Action"] : nil;
            explicitClear = [(c[@"ClearBackground"] ?: @(NO)) boolValue]
                         || (c[@"SelectedFile"] && [c[@"SelectedFile"] isKindOfClass:[NSString class]] && [c[@"SelectedFile"] length] == 0);
            NSMutableDictionary *persist = [c mutableCopy];
            [persist removeObjectsForKeys:@[@"Action", @"ClearBackground"]];
            // 纯命令不下发持久配置，避免刷新后重复执行
            if (persist.count > 0) {
                cfg = persist;
                NSData *cacheData = [NSJSONSerialization dataWithJSONObject:persist options:0 error:nil];
                [cacheData writeToFile:FBCachePath() atomically:YES];
            } else {
                cfg = nil;
            }
        }
    }

    // 2) 本地缓存（防止用户复制别的文字后配置丢失）
    if (!cfg) {
        NSData *cached = [NSData dataWithContentsOfFile:FBCachePath()];
        NSDictionary *c = cached ? [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil] : nil;
        if ([c isKindOfClass:[NSDictionary class]]) cfg = c;
    }

    // 3) plist 文件（Filza 直接编辑）
    NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:kFBPlistPath]
                      ?: [NSDictionary dictionaryWithContentsOfFile:kFBPlistPathAlt]
                      ?: @{};

    id v = nil;
    self.enabled      = (v = (cfg[@"Enabled"]       ?: file[@"Enabled"]))       ? [v boolValue]   : kFBDefaultEnabled;
    self.dim          = (v = (cfg[@"DimAlpha"]      ?: file[@"DimAlpha"]))      ? [v floatValue]  : kFBDefaultDim;
    self.soundEnabled = (v = (cfg[@"SoundEnabled"]  ?: file[@"SoundEnabled"]))  ? [v boolValue]   : kFBDefaultSoundEnabled;

    // 选中素材：SelectedFile / SelectedPath 优先，其次显式 ImagePath / VideoPath，最后默认图
    NSString *sel = (v = (cfg[@"SelectedPath"] ?: cfg[@"SelectedFile"])) ? [v description] : nil;

    self.selectedPath = explicitClear ? nil : FBResolveSelection(sel);
    self.selectedFile = self.selectedPath.lastPathComponent;

    if (self.selectedPath.length && [[NSFileManager defaultManager] fileExistsAtPath:self.selectedPath]) {
        if (FBIsVideoPath(self.selectedPath)) {
            self.videoPath = self.selectedPath;
            self.imagePath = nil;
        } else {
            self.videoPath = nil;
            self.imagePath = self.selectedPath;
        }
    } else {
        self.videoPath = (v = (cfg[@"VideoPath"] ?: file[@"VideoPath"])) ? [v description] : nil;
        self.imagePath = (v = (cfg[@"ImagePath"] ?: file[@"ImagePath"])) ? [v description] : kFBDefaultImage;
    }

    NSString *b64 = cfg[@"ImageB64"];
    UIImage *b64img = nil;
    if ([b64 isKindOfClass:[NSString class]] && b64.length > 100) {
        NSData *imgData = [[NSData alloc] initWithBase64EncodedString:b64
                                                              options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (imgData) b64img = [UIImage imageWithData:imgData];
    }
    self.clipboardImage = b64img;

    FBLog(@"reload enabled=%d dim=%.2f sound=%d selected=%@ video=%@ clipImage=%@",
          self.enabled, self.dim, self.soundEnabled,
          self.selectedFile ?: @"(默认)", self.videoPath ?: @"(无)", b64img ? @"yes" : @"no");

    if (command.length) {
        [self handleCommand:command];
    } else {
        [self syncVideoPlayback];
    }
}

- (void)handleCommand:(NSString *)cmd {
    NSString *c = cmd.lowercaseString;
    FBLog(@"command: %@", cmd);
    if ([c isEqualToString:@"refresh"] || [c isEqualToString:@"refreshfolders"]) {
        [[self class] cancelPreviousPerformRequestsWithTarget:self selector:@selector(cmdRefresh) object:nil];
        [self performSelector:@selector(cmdRefresh) withObject:nil afterDelay:0.05];
    } else if ([c isEqualToString:@"reset"] || [c isEqualToString:@"restoredefaults"]) {
        [self resetDefaults];
        [self performSelector:@selector(cmdRefresh) withObject:nil afterDelay:0.05];
    } else if ([c isEqualToString:@"clear"] || [c isEqualToString:@"clearbackground"]) {
        [self clearSelection];
        [self performSelector:@selector(cmdRefresh) withObject:nil afterDelay:0.05];
    } else if ([c isEqualToString:@"status"] || [c isEqualToString:@"viewconfig"]) {
        [self writeStatus];
    } else if ([c isEqualToString:@"openfolder"] || [c isEqualToString:@"openmaterialfolder"]) {
        NSURL *url = [NSURL URLWithString:@"filza://var/mobile/Library/FolderBackground"];
        if (url) {
            [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
        }
    }
}

- (void)cmdRefresh {
    FBRefreshVisible();
}

- (NSDictionary *)statusDictionary {
    return @{
        @"Plugin"       : @"怂皮花蛋的文件夹",
        @"Version"      : @"0.0.2",
        @"Enabled"      : @(self.enabled),
        @"DimAlpha"     : @(self.dim),
        @"SoundEnabled" : @(self.soundEnabled),
        @"SelectedFile" : self.selectedFile ?: @"",
        @"SelectedPath" : self.selectedPath ?: @"",
        @"ImagePath"    : self.imagePath ?: @"",
        @"VideoPath"    : self.videoPath ?: @"",
        @"FolderPath"   : kFBMaterialDir,
        @"Assets"       : FBListAssets(),
        @"FolderOpen"   : @(self.folderOpen)
    };
}

- (void)writeStatus {
    NSDictionary *dict = [self statusDictionary];
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:NSJSONWritingPrettyPrinted error:nil];
    [data writeToFile:kFBStatusPath atomically:YES];
    FBLog(@"status: %@", dict);
}

- (UIImage *)currentImage {
    if (self.clipboardImage) return self.clipboardImage;
    NSString *p = self.imagePath;
    if (p.length == 0) return nil;
    if (FBIsGIFPath(p)) return FBAnimatedGIFAtPath(p);
    return [UIImage imageWithContentsOfFile:p];
}

- (void)syncVideoPlayback {
    if (!_player) return;
    BOOL shouldPlay = self.folderOpen && self.enabled;
    BOOL audible = shouldPlay && self.soundEnabled;
    _player.muted = !audible;
    if (shouldPlay) {
        [_player play];
    } else {
        [_player pause];
    }
}

- (void)stopVideoPlayback {
    [_player pause];
    _player.muted = YES;
}

- (void)applyToView:(UIView *)host {
    // 图片层
    UIImageView *iv = (UIImageView *)[host viewWithTag:kFBIVTag];
    if (!iv) {
        iv = [[UIImageView alloc] initWithFrame:host.bounds];
        iv.tag = kFBIVTag;
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.clipsToBounds = YES;
        iv.userInteractionEnabled = NO;
        iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [host addSubview:iv];
    }
    iv.frame = host.bounds;

    NSString *vp = self.videoPath;
    BOOL videoOK = (vp.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:vp]);

    if (videoOK) {
        if (!self.playerLayer || ![vp isEqualToString:self.loadedVideoPath]) {
            [self.playerLayer removeFromSuperlayer];
            [self.player pause];
            AVPlayerItem *item = [AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:vp]];
            AVQueuePlayer *q = [AVQueuePlayer queuePlayerWithItems:@[item]];
            q.muted = YES; // 先静音创建，随后按开关与文件夹状态同步
            AVPlayerLooper *looper = [AVPlayerLooper playerLooperWithPlayer:q templateItem:item];
            AVPlayerLayer *pl = [AVPlayerLayer playerLayerWithPlayer:q];
            pl.videoGravity = AVLayerVideoGravityResizeAspectFill;
            self.player = q;
            self.looper = looper;
            self.playerLayer = pl;
            self.loadedVideoPath = vp;
            FBLog(@"video layer created: %@", vp);
        }
        if (self.playerLayer.superlayer != host.layer) {
            [host.layer insertSublayer:self.playerLayer atIndex:0];
        }
        self.playerLayer.frame = host.bounds;
        [self syncVideoPlayback];
        iv.hidden = YES;
    } else {
        [self stopVideoPlayback];
        [self.playerLayer removeFromSuperlayer];
        iv.hidden = NO;
        UIImage *img = [self currentImage];
        if (img) {
            iv.image = img;
            iv.backgroundColor = [UIColor clearColor];
        } else {
            // 没有自定义图片时给一个可辨认的暗色底，方便确认插件已生效
            iv.image = nil;
            iv.backgroundColor = [UIColor colorWithRed:0.09 green:0.11 blue:0.20 alpha:1.0];
        }
    }

    // 暗化遮罩：保证图标文字可读，0 为完全不压暗
    UIView *dim = [host viewWithTag:kFBDimTag];
    if (!dim) {
        dim = [[UIView alloc] initWithFrame:host.bounds];
        dim.tag = kFBDimTag;
        dim.userInteractionEnabled = NO;
        dim.backgroundColor = [UIColor blackColor];
        dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [host addSubview:dim];
    }
    dim.frame = host.bounds;
    dim.alpha = MIN(MAX(self.dim, 0.0f), 1.0f);
    dim.hidden = (dim.alpha <= 0.001f);
}

@end

#pragma mark - 刷新已存在的视图

static void FBWalk(UIView *v) {
    static Class clipCls = Nil;
    if (!clipCls) clipCls = NSClassFromString(@"SBFloatyFolderBackgroundClipView");
    if (clipCls && [v isKindOfClass:clipCls]) [v setNeedsLayout];
    for (UIView *s in v.subviews) FBWalk(s);
}

static void FBRefreshVisible(void) {
    for (UIWindow *w in [UIApplication sharedApplication].windows) FBWalk(w);
}

#pragma mark - Hooks

%hook SBFloatyFolderView

// 系统毛玻璃 alpha 归零，让自定义背景露出来
- (void)setBackgroundAlpha:(CGFloat)alpha {
    if ([FBState shared].enabled) %orig(0.0);
    else %orig(alpha);
}

// 文件夹视图隐藏时兜底静音视频
- (void)setHidden:(BOOL)hidden {
    %orig(hidden);
    FBState *st = [FBState shared];
    if (hidden) {
        st.folderOpen = NO;
        [st stopVideoPlayback];
    } else {
        st.folderOpen = YES;
        [st syncVideoPlayback];
    }
}

%end

%hook SBFolderController

- (void)folderControllerWillOpen:(id)arg1 {
    %orig(arg1);
    FBState *st = [FBState shared];
    st.folderOpen = YES;
    [st syncVideoPlayback];
}

- (void)folderControllerWillClose:(id)arg1 {
    FBState *st = [FBState shared];
    st.folderOpen = NO;
    [st stopVideoPlayback];
    %orig(arg1);
}

%end

%hook SBFloatyFolderBackgroundClipView

- (void)layoutSubviews {
    %orig;

    FBState *st = [FBState shared];
    UIView *bg = [self backgroundView];
    UIView *custom = [self viewWithTag:kFBBGTag];

    if (!st.enabled) {
        custom.hidden = YES;
        bg.alpha = 1.0;
        [st stopVideoPlayback];
        return;
    }

    if (!custom) {
        custom = [[UIView alloc] initWithFrame:self.bounds];
        custom.tag = kFBBGTag;
        custom.userInteractionEnabled = NO;
        custom.clipsToBounds = YES;
        custom.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        if (bg && bg.superview == self) [self insertSubview:custom aboveSubview:bg];
        else [self addSubview:custom];
        FBLog(@"custom background attached");
    }

    custom.hidden = NO;
    custom.frame = self.bounds;
    bg.alpha = 0.0;

    CGFloat radius = 0.0;
    @try { radius = [self cornerRadius]; } @catch (NSException *e) { }
    custom.layer.cornerRadius = radius;
    custom.layer.masksToBounds = YES;

    // 文件夹视图正在布局即视为展开态
    st.folderOpen = YES;
    [st applyToView:custom];
}

%end

%ctor {
    FBLog(@"loaded (怂皮花蛋的文件夹 0.0.2)");
    [FBState shared];
    NSArray *names = @[
        FBNotification(@"changed"),
        FBNotification(@"refresh"),
        FBNotification(@"reset"),
        FBNotification(@"status"),
        FBNotification(@"openfolder"),
        FBNotification(@"clear")
    ];
    static int tokens[6];
    for (NSUInteger i = 0; i < names.count; i++) {
        NSString *name = names[i];
        notify_register_dispatch(name.UTF8String, &tokens[i], dispatch_get_main_queue(), ^(int state) {
            FBState *st = [FBState shared];
            NSString *suffix = [name lastPathComponent];
            if ([suffix isEqualToString:@"changed"]) {
                [st reload];
                FBRefreshVisible();
            } else {
                [st handleCommand:suffix];
            }
        });
    }
}
