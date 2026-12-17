// ============================================================================
//  SuperFudai.m
//  抖音直播间「超级福袋」自动参与 dylib
//
//  架构
//  ---------------------------------------------------------------------------
//  1. 选择器驱动：运行时枚举全部类，谁实现目标 selector 就钩谁。
//     类名改了不影响，不需要事先知道类名。
//  2. 签名安全：挂钩前查 method type encoding，参数是对象还是标量、返回是不是
//     void，一律按编码决定，绝不把标量寄存器当指针解引用。
//  3. 福袋面板由 Lynx 渲染，递归 UIView 树找不到 UIButton。
//     参与走内部接口，签名 / token 全走 App 自己的代码路径。
//  4. 配置 Documents/SFConfig.plist，改参数不必重编译。
//  5. 日志 Documents/SF.log，不接 Xcode 也能取。
//  6. 状态变更全部收敛到主队列，避免多线程竞争。
//
//  行为
//  ---------------------------------------------------------------------------
//  - 倒计时剩余 <= threshold 秒时自动参与
//  - 未中奖：自动等下一轮（可关）
//  - 中奖：冻结全部自动动作，屏幕保持常亮，停在原界面等手动处理
// ============================================================================

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <string.h>
#include <mach/mach_time.h>

// ---- IOHIDEvent（IOKit 私有符号，iOS SDK 无公开头文件）----
// IOHIDEvent 就是 iOS 的系统级触摸注入，等价 adb shell input tap。
typedef struct __IOHIDEvent *IOHIDEventRef;
typedef double IOHIDFloat;

extern IOHIDEventRef IOHIDEventCreateDigitizerEvent(
    CFAllocatorRef allocator, uint64_t timeStamp, uint32_t type,
    uint32_t index, uint32_t identity, uint32_t eventMask, uint32_t buttonMask,
    IOHIDFloat x, IOHIDFloat y, IOHIDFloat z,
    IOHIDFloat tipPressure, IOHIDFloat barrelPressure,
    Boolean range, Boolean touch, uint32_t options);

extern void IOHIDEventSetIntegerValue(IOHIDEventRef event, uint32_t field, CFIndex value);

#define kIOHIDEventFieldDigitizerIsDisplayIntegrated 0x00190000u
#define kIOHIDDigitizerHandType 3u
#define kIOHIDDigitizerMaskRangeTouch 0x03u

@interface SFOverlay : NSObject
+ (void)install;                          // 挂到 keyWindow，装不上会自动重试
+ (void)updateStatus:(NSString *)status;  // 更新浮标文字
+ (void)toast:(NSString *)msg;            // 顶部闪一下，2 秒消失
+ (void)setEnabledState:(BOOL)on;         // 外部同步开关状态（换房自动恢复用）
+ (void)syncToggleBtn;                    // 刷新开关按钮外观
+ (void)refreshLogOnly;                   // 只刷日志区
+ (void)onExport;                         // 导出日志
@end

#pragma mark - 类型别名

typedef id __attribute__((ns_returns_retained)) (*SF_MsgSend0)(id, SEL);
typedef void (*SF_ImpV0)(id, SEL);
typedef void (*SF_ImpV1O)(id, SEL, id);
typedef void (*SF_ImpV2O)(id, SEL, id, id);
typedef void (*SF_ImpV1LL)(id, SEL, long long);
typedef void (*SF_ImpV1I)(id, SEL, int);

#pragma mark - 配置

static NSInteger g_threshold   = 60;   // 剩余 <= N 秒参与，默认 1 分钟
static NSInteger g_cooldown    = 15;  // 两次参与最小间隔，默认 15 秒
static NSInteger g_maxRounds   = 0;
static BOOL      g_retryOnLose = YES;
static BOOL      g_freezeOnWin = YES;
static BOOL      g_enabled     = YES;

#pragma mark - 日志

static NSFileHandle *g_logHandle;

static void sf_log(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void sf_log(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSString *stamp = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                     dateStyle:NSDateFormatterNoStyle
                                                     timeStyle:NSDateFormatterMediumStyle];
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", stamp, msg];
    NSLog(@"[SuperFudai] %@", msg);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (!g_logHandle) {
            NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                             NSUserDomainMask, YES).firstObject;
            NSString *path = [docs stringByAppendingPathComponent:@"SF.log"];
            [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
            g_logHandle = [NSFileHandle fileHandleForWritingAtPath:path];
        }
        @try {
            [g_logHandle seekToEndOfFile];
            [g_logHandle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        } @catch (__unused NSException *e) { }
    });
}

#pragma mark - 状态

static NSString *g_lotteryId;
static NSString *g_roomId;
static NSString *g_anchorId;
static long long  g_remaining = -1;
static long long  g_drawTime  = -1;
static BOOL       g_joined    = NO;
static BOOL       g_won       = NO;
static BOOL       g_active    = NO;
static NSInteger  g_rounds    = 0;
static BOOL       g_frozen    = NO;

static NSDate *g_lastJoinAt;
static NSTimeInterval g_joinedLockUntil = 0;   // UI 点击锁定截止时间戳
static __weak id g_model;
static Class     g_joinClass = Nil;
static SEL       g_joinSel   = NULL;

static NSMutableArray<NSString *> *g_hookLog;
static NSMutableArray<NSString *> *g_joinClassNames;

#pragma mark - 主队列安全

// 已在主线程就直接跑，否则 sync 进主队列。
// 不加这个的话：sf_dispatch 已经把回调丢到主队列，absorb 里再 sync 回主队列 = 自己等自己。
static void sf_onMainSync(void (^b)(void)) {
    if ([NSThread isMainThread]) b();
    else dispatch_sync(dispatch_get_main_queue(), b);
}

#pragma mark - 前置声明

static void sf_loadConfig(void);
static void sf_absorbModel(id obj);
static void sf_absorbCountdown(long long num, id obj);
static void sf_absorbResult(id obj, long long num);
static void sf_settle(BOOL win, NSString *from);
static void sf_armNewRound(void);
static void sf_fireJoin(void);
static void sf_installHooks(void);
static void sf_installNetworkTap(void);
static BOOL sf_replayJoin(void);
static BOOL sf_haveJoinTemplate(void);
static BOOL sf_tapView(UIView *v);
static BOOL sf_tryUIClick(void);
static BOOL sf_synthTap(UIView *v);
static BOOL sf_directTouches(UIView *v);
static BOOL sf_accessibilityTap(UIView *v);
static void sf_logAncestors(UIView *v);
static BOOL sf_selectInTableView(UIView *v);
static BOOL sf_coordinateTap(UIView *v);
static BOOL sf_inLotteryContext(UIView *v);
static NSString *sf_ancestorSig(UIView *v, int depth);
static UIWindow *SFKeyWindow(void);
static BOOL sf_isOverlayView(UIView *v);
static void sf_collect(UIView *root, NSMutableArray *out, Class cls);
static void sf_startTimer(void);
static void sf_stopTimer(void);
static BOOL sf_is_frozen(void);

#pragma mark - 配置

static void sf_loadConfig(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                     NSUserDomainMask, YES).firstObject;
    NSString *p = [docs stringByAppendingPathComponent:@"SFConfig.plist"];
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
    if (!d) {
        NSString *bp = [[NSBundle mainBundle] pathForResource:@"SFConfig" ofType:@"plist"];
        if (bp.length) d = [NSDictionary dictionaryWithContentsOfFile:bp];
    }
    if (!d) { sf_log(@"未找到 SFConfig.plist，用默认配置"); return; }

    sf_log(@"加载配置 %@", d);
    if (d[@"threshold"])   g_threshold   = [d[@"threshold"] integerValue];
    if (d[@"maxSeconds"])  g_threshold   = [d[@"maxSeconds"] integerValue];
    if (d[@"cooldown"])    g_cooldown    = [d[@"cooldown"] integerValue];
    if (d[@"maxRounds"])   g_maxRounds   = [d[@"maxRounds"] integerValue];
    if (d[@"retryOnLose"]) g_retryOnLose = [d[@"retryOnLose"] boolValue];
    if (d[@"freezeOnWin"]) g_freezeOnWin = [d[@"freezeOnWin"] boolValue];
    if (d[@"enabled"])     g_enabled     = [d[@"enabled"] boolValue];
}

static BOOL sf_is_frozen(void) { return g_frozen; }

#pragma mark - 类型编码

static NSMethodSignature *sf_sig(Method m) {
    const char *t = method_getTypeEncoding(m);
    return t ? [NSMethodSignature signatureWithObjCTypes:t] : nil;
}

static BOOL sf_argIsObject(NSMethodSignature *sig, NSUInteger i) {
    if (!sig || i >= sig.numberOfArguments) return NO;
    const char *t = [sig getArgumentTypeAtIndex:i];
    return t && t[0] == '@';
}

static BOOL sf_retIsVoid(NSMethodSignature *sig) {
    const char *t = sig.methodReturnType;
    return t && t[0] == 'v';
}

#pragma mark - 安全 KVC

static NSString *sf_str(id obj, NSArray<NSString *> *keys) {
    for (NSString *k in keys) {
        @try {
            id v = [obj valueForKey:k];
            if ([v isKindOfClass:[NSString class]] && ((NSString *)v).length) return v;
            if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
        } @catch (__unused NSException *e) { }
    }
    return nil;
}

static long long sf_num(id obj, NSArray<NSString *> *keys, long long fallback) {
    for (NSString *k in keys) {
        @try {
            id v = [obj valueForKey:k];
            if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v longLongValue];
            if ([v isKindOfClass:[NSString class]]) {
                long long x = [(NSString *)v longLongValue];
                if (x > 0) return x;
            }
        } @catch (__unused NSException *e) { }
    }
    return fallback;
}

#pragma mark - 吸收：模型

static void sf_absorbModel(id obj) {
    if (!obj || ![obj isKindOfClass:[NSObject class]]) return;

    NSString *lid = sf_str(obj, @[@"lotteryId", @"lottery_id", @"lotteryID",
                                  @"idStr", @"id", @"activityId", @"activity_id"]);
    NSString *rid = sf_str(obj, @[@"roomId", @"room_id", @"roomID"]);
    NSString *aid = sf_str(obj, @[@"anchorId", @"anchor_id", @"ownerId", @"hostId"]);

    __block BOOL changed = NO;
    __block BOOL roomChanged = NO;
    sf_onMainSync( ^{
        if (lid.length && ![lid isEqualToString:g_lotteryId ?: @""]) {
            g_lotteryId = lid; changed = YES;
        }
        if (rid.length && ![rid isEqualToString:g_roomId ?: @""]) {
            g_roomId = rid; changed = YES; roomChanged = YES;
        }
        if (aid.length && ![aid isEqualToString:g_anchorId ?: @""]) {
            g_anchorId = aid; changed = YES;
        }
        g_model = obj;
        g_active = YES;

        for (NSString *cn in g_joinClassNames) {
            Class c = NSClassFromString(cn);
            if (c && [obj isKindOfClass:c]) {
                g_joinClass = c;
                for (NSString *sn in @[@"onLotteryButtonClick", @"lotteryClicked",
                                       @"lotteryItemClick", @"lotteryItemDidClick"]) {
                    SEL s = NSSelectorFromString(sn);
                    if ([obj respondsToSelector:s]) { g_joinSel = s; break; }
                }
                if (g_joinSel) break;
            }
        }
    });

    if (roomChanged) {
        sf_log(@"[ROOM] 切换直播间 room=%@", g_roomId ?: @"-");
        sf_armNewRound();                       // 清上一轮 lotteryId / 已参与 / 剩余秒
        sf_onMainSync(^{ g_joinedLockUntil = 0; });
        if (!g_enabled) {
            g_enabled = YES;
            sf_log(@"[ROOM] 新直播间，自动恢复运行");
            [SFOverlay setEnabledState:YES];
        }
    }

    static NSString *lastSig = nil;
    NSString *sig = [NSString stringWithFormat:@"%@|%@|%@",
                     g_lotteryId ?: @"", g_roomId ?: @"", g_anchorId ?: @""];
    if (![sig isEqualToString:lastSig ?: @""]) {
        lastSig = sig;
        sf_log(@"[MODEL] class=%@ lottery=%@ room=%@ anchor=%@ changed=%d",
               NSStringFromClass([obj class]),
               g_lotteryId ?: @"-", g_roomId ?: @"-", g_anchorId ?: @"-", (int)changed);
    }
}

#pragma mark - 吸收：倒计时

static void sf_absorbCountdown(long long num, id obj) {
    if (sf_is_frozen()) return;

    long long v = num;
    if (v <= 0 && obj) {
        v = sf_num(obj, @[@"remainTime", @"remain_time", @"leftTime", @"leftSeconds",
                          @"countdown", @"countDown", @"surplus", @"surplusTime",
                          @"duration", @"seconds", @"timeLeft"], -1);
    }
    if (v < 0 || v > 86400) return;

    __block long long cur = 0;
    sf_onMainSync( ^{
        g_remaining = v;
        g_active = YES;
        cur = v;
    });
    static long long lastShown = -999;
    if (cur != lastShown) {
        lastShown = cur;
        sf_log(@"[CD] remain=%lld (threshold=%ld) src=%@",
               cur, (long)g_threshold, obj ? NSStringFromClass([obj class]) : @"setter-arg");
    }
}

#pragma mark - 吸收：结果

static void sf_absorbResult(id obj, long long num) {
    if (sf_is_frozen()) return;

    BOOL win = NO;
    if (obj) {
        NSString *blob = nil;
        @try { blob = [obj description]; } @catch (__unused NSException *e) { }

        win = sf_num(obj, @[@"isWin", @"is_win", @"win", @"isWinner", @"is_winner",
                            @"isHit", @"is_hit", @"isAwarded", @"awarded"], 0) > 0;

        if (!win && blob.length) {
            for (NSString *k in @[@"恭喜", @"中奖", @"获得奖品", @"已中奖"]) {
                if ([blob rangeOfString:k].location != NSNotFound) { win = YES; break; }
            }
        }
        if (!win) {
            long long st = sf_num(obj, @[@"status", @"result", @"state", @"drawStatus"], -1);
            if (st == 1 || st == 2) win = YES;
        }
    } else {
        win = (num > 0);
    }

    NSString *reason = obj ? NSStringFromClass([obj class]) : @"scalar";
    sf_settle(win, reason);
}

#pragma mark - 结算

static void sf_settle(BOOL win, NSString *from) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_frozen) return;

        if (win) {
            g_won = YES;
            if (g_freezeOnWin) {
                g_frozen = YES;
                [UIApplication sharedApplication].idleTimerDisabled = YES;
                sf_stopTimer();
                sf_log(@"★★★ 中奖 ★★★ 来源=%@，自动流程已冻结，停在界面等手动处理", from);
                [SFOverlay toast:@"★★ 中奖 ★★"];
                [SFOverlay updateStatus:@"★已中奖·冻结"];
            } else {
                sf_log(@"中奖（来源=%@），freezeOnWin=NO，继续下一轮", from);
                sf_armNewRound();
            }
            return;
        }

        sf_log(@"未中奖（来源=%@）", from);
        [SFOverlay updateStatus:@"未中奖·继续"];
        if (g_retryOnLose) {
            if (g_maxRounds > 0 && g_rounds >= g_maxRounds) {
                sf_log(@"已达最大轮次 %ld，停止", (long)g_maxRounds);
                sf_stopTimer();
                return;
            }
            sf_armNewRound();
        } else {
            sf_log(@"retryOnLose=NO，停止");
            sf_stopTimer();
        }
    });
}

static void sf_armNewRound(void) {
    g_joined = NO;
    g_active = NO;
    g_lotteryId = nil;
    g_remaining = -1;
    g_drawTime = -1;
}

#pragma mark - 参与

static void sf_fireJoin(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_frozen || g_joined) return;

        if (g_lastJoinAt &&
            [[NSDate date] timeIntervalSinceDate:g_lastJoinAt] < (NSTimeInterval)g_cooldown) {
            return;
        }

        // ── 首选：UI 识别 + 模拟点击（看得见效果）──
        if (sf_tryUIClick()) {
            g_rounds += 1;
            g_joined = YES;
            g_lastJoinAt = [NSDate date];
            sf_log(@"第 %ld 轮参与（UI 点击）", (long)g_rounds);
            [SFOverlay updateStatus:@"已触发点击"];
            return;
        }

        // ── 次选：复刻真实参与请求 ──
        if (sf_haveJoinTemplate()) {
            g_rounds += 1;
            g_joined = YES;
            g_lastJoinAt = [NSDate date];
            BOOL ok = sf_replayJoin();
            sf_log(@"第 %ld 轮参与（网络复刻）→ %@",
                   (long)g_rounds, ok ? @"已发出" : @"失败");
            [SFOverlay updateStatus:@"参与中·等开奖"];
            return;
        }

        // ── 兜底：ObjC 内部接口（旧路径，保留以防复刻不可用）──
        sf_log(@"[REPLAY] 尚无请求模板，走 ObjC 兜底（建议先手动点一次参加做采集）");

        id target = g_model;
        BOOL ok = (target && [target respondsToSelector:@selector(onLotteryButtonClick)]);

        if (!ok) {
            for (NSString *cn in @[@"AWELiveCommercialLotteryComponent",
                                   @"AWELiveCommercialLotteryFloatingView",
                                   @"IESLiveLotteryStore",
                                   @"IESLiveLotteryFragment",
                                   @"IESLiveLotteryApi"]) {
                Class c = NSClassFromString(cn);
                if (!c) continue;
                id inst = nil;
                for (NSString *sm in @[@"sharedInstance", @"shared", @"sharedManager",
                                       @"manager", @"defaultCenter"]) {
                    SEL s = NSSelectorFromString(sm);
                    if ([c respondsToSelector:s]) {
                        inst = ((SF_MsgSend0)objc_msgSend)((id)c, s);
                        if (inst) break;
                    }
                }
                if (inst && [inst respondsToSelector:@selector(onLotteryButtonClick)]) {
                    target = inst; ok = YES; break;
                }
            }
        }

        if (!ok) {
            sf_log(@"未找到参与入口（复刻模板也没有，ObjC 也没有），跳过");
            return;
        }

        g_rounds += 1;
        g_joined = YES;
        g_lastJoinAt = [NSDate date];
        sf_log(@"第 %ld 轮参与（ObjC 兜底）→ %@ onLotteryButtonClick",
               (long)g_rounds, NSStringFromClass([target class]));
        @try {
            ((SF_ImpV0)objc_msgSend)(target, @selector(onLotteryButtonClick));
            sf_log(@"参与调用已发出");
            [SFOverlay updateStatus:@"参与中·等开奖"];
        } @catch (__unused NSException *e) {
            sf_log(@"参与调用异常 %@", e.reason ?: @"");
            g_joined = NO;
        }
    });
}

#pragma mark - 选择器表

typedef NS_ENUM(NSInteger, SFKind) {
    SFKindModel = 0,
    SFKindCountdown,
    SFKindResult,
    SFKindJoin,
    SFKindOpen,
};

typedef struct {
    const char *needle;
    SFKind      kind;
} SFNeedle;

static const SFNeedle kNeedles[] = {
    // ---- 真实 selector（AwemeCore __objc_methname 实测，见 sel_lottery.txt）----
    { "p_receiveLotteryModel",         SFKindModel     },
    { "setLotteryModel",               SFKindModel     },
    { "setLotteryInfo",                SFKindModel     },
    { "setCurrentLottery",             SFKindModel     },
    { "setLotteryConfig",              SFKindModel     },

    { "p_countDownLottery",            SFKindCountdown },
    { "p_handleLotteryCountDown",      SFKindCountdown },
    { "setLotteryDrawTime",            SFKindCountdown },

    { "receivedLotteryEndForResult",   SFKindResult    },
    { "receivedLotteryNotApproved",    SFKindResult    },
    { "checkToShowLotteryResult",      SFKindResult    },
    { "setLotteryResultResponseModel", SFKindResult    },
    { "setDrawLotteryResult",          SFKindResult    },

    { "onLotteryButtonClick",          SFKindJoin      },
    { "lotteryClicked",                SFKindJoin      },
    { "lotteryItemClick",              SFKindJoin      },
    { "lotteryItemDidClick",           SFKindJoin      },

    { "lotteryFloatingViewClicked",    SFKindOpen      },
};
static const NSUInteger kNeedleCount = sizeof(kNeedles) / sizeof(kNeedles[0]);

static BOOL sf_classLooksRelevant(const char *cname) {
    if (!cname) return NO;
    static const char *kws[] = {
        "lottery", "fudai", "lucky", "jackpot", "benefit",
        "redpacket", "prize", "award", "draw", "liveactivity"
    };
    for (size_t i = 0; i < sizeof(kws) / sizeof(kws[0]); i++) {
        if (strcasestr(cname, kws[i])) return YES;
    }
    return NO;
}

static BOOL sf_selMatches(SEL sel, SFKind *outKind) {
    const char *name = sel_getName(sel);
    if (!name) return NO;
    for (NSUInteger i = 0; i < kNeedleCount; i++) {
        if (strcasestr(name, kNeedles[i].needle)) {
            if (outKind) *outKind = kNeedles[i].kind;
            return YES;
        }
    }
    return NO;
}

#pragma mark - 分发

static NSMutableDictionary *g_fireCounts;
static void sf_dispatch(SFKind kind, id self, id obj, long long num) {
    if (!self) return;
    @try {
        @synchronized ([SFOverlay class]) {
            if (!g_fireCounts) g_fireCounts = [NSMutableDictionary new];
            NSString *k = [NSString stringWithFormat:@"%ld:%@", (long)kind, NSStringFromClass([self class])];
            NSInteger n = [g_fireCounts[k] integerValue] + 1;
            g_fireCounts[k] = @(n);
            if (n <= 3) {
                sf_log(@"[HIT] kind=%ld class=%@ obj=%@ n=%ld",
                       (long)kind, NSStringFromClass([self class]),
                       obj ? NSStringFromClass([obj class]) : @"-", (long)n);
            }
        }
    } @catch (__unused NSException *e) {}
    dispatch_async(dispatch_get_main_queue(), ^{
        switch (kind) {
            case SFKindModel:     sf_absorbModel(obj ?: self); break;
            case SFKindCountdown: sf_absorbCountdown(num, obj); break;
            case SFKindResult:    sf_absorbResult(obj, num); break;
            case SFKindJoin:      break;
            case SFKindOpen:      break;
        }
    });
}

#pragma mark - 挂钩

static void sf_hookOne(Class cls, Method m, SFKind kind) {
    NSMethodSignature *sig = sf_sig(m);
    if (!sig) return;
    if (sig.numberOfArguments < 2) return;
    if (!sf_retIsVoid(sig)) return;

    SEL sel = method_getName(m);
    IMP orig = method_getImplementation(m);
    NSUInteger nargs = sig.numberOfArguments - 2;

    // 形状 0：-(void)foo
    if (nargs == 0) {
        IMP imp = imp_implementationWithBlock(^(id self) {
            sf_dispatch(kind, self, nil, 0);
            if (orig) ((SF_ImpV0)orig)(self, sel);
        });
        method_setImplementation(m, imp);
        [g_hookLog addObject:[NSString stringWithFormat:@"%@ %s [v@:]",
                              NSStringFromClass(cls), sel_getName(sel)]];
        return;
    }

    // 形状 1：-(void)setFoo:(id)
    if (nargs == 1 && sf_argIsObject(sig, 2)) {
        IMP imp = imp_implementationWithBlock(^(id self, id a1) {
            sf_dispatch(kind, self, a1, 0);
            if (orig) ((SF_ImpV1O)orig)(self, sel, a1);
        });
        method_setImplementation(m, imp);
        [g_hookLog addObject:[NSString stringWithFormat:@"%@ %s [v@:@]",
                              NSStringFromClass(cls), sel_getName(sel)]];
        return;
    }

    // 形状 2：-(void)setFoo:(标量) —— 按大小装块，绝不解引用
    if (nargs == 1 && !sf_argIsObject(sig, 2)) {
        NSUInteger sz = 0;
        NSGetSizeAndAlignment([sig getArgumentTypeAtIndex:2], &sz, NULL);
        if (sz == 8) {
            IMP imp = imp_implementationWithBlock(^(id self, long long a1) {
                sf_dispatch(kind, self, nil, a1);
                if (orig) ((SF_ImpV1LL)orig)(self, sel, a1);
            });
            method_setImplementation(m, imp);
        } else if (sz == 4) {
            IMP imp = imp_implementationWithBlock(^(id self, int a1) {
                sf_dispatch(kind, self, nil, (long long)a1);
                if (orig) ((SF_ImpV1I)orig)(self, sel, a1);
            });
            method_setImplementation(m, imp);
        } else {
            return;
        }
        [g_hookLog addObject:[NSString stringWithFormat:@"%@ %s [v@:%luB]",
                              NSStringFromClass(cls), sel_getName(sel), (unsigned long)sz]];
        return;
    }

    // 形状 3：-(void)foo:(id)a bar:(id)b
    if (nargs == 2 && sf_argIsObject(sig, 2) && sf_argIsObject(sig, 3)) {
        IMP imp = imp_implementationWithBlock(^(id self, id a1, id a2) {
            sf_dispatch(kind, self, a1, 0);
            sf_dispatch(kind, self, a2, 0);
            if (orig) ((SF_ImpV2O)orig)(self, sel, a1, a2);
        });
        method_setImplementation(m, imp);
        [g_hookLog addObject:[NSString stringWithFormat:@"%@ %s [v@:@@]",
                              NSStringFromClass(cls), sel_getName(sel)]];
        return;
    }
}

static void sf_installHooks(void) {
    g_hookLog = [NSMutableArray new];
    g_joinClassNames = [NSMutableArray new];

    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    sf_log(@"扫描 %u 个类", count);

    NSMutableSet<NSString *> *seen = [NSMutableSet new];

    for (unsigned int i = 0; i < count; i++) {
        Class c = classes[i];
        const char *cname = class_getName(c);
        if (!sf_classLooksRelevant(cname)) continue;

        unsigned int mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        for (unsigned int j = 0; j < mc; j++) {
            SEL sel = method_getName(ms[j]);
            SFKind kind;
            if (!sf_selMatches(sel, &kind)) continue;

            NSString *key = [NSString stringWithFormat:@"%s:%s", cname, sel_getName(sel)];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];

            if (kind == SFKindJoin || kind == SFKindOpen) {
                NSString *cn = [NSString stringWithUTF8String:cname];
                if (![g_joinClassNames containsObject:cn]) {
                    [g_joinClassNames addObject:cn];
                }
            }

            sf_hookOne(c, ms[j], kind);
        }
        if (ms) free(ms);
    }
    // 第二遍：关键 selector 不看类名，全类扫。
    // 主类可能被子类 override，或落在名字不含 lottery 的类上 —— 那样第一遍永远钩不到。
    static const char *kCrit[] = {
        "onLotteryButtonClick", "lotteryFloatingViewClicked", "lotteryFloatingViewClicked:",
        "lotteryItemDidClick", "lotteryItemClick",
        "p_countDownLottery:", "p_handleLotteryCountDownIfNeeded:",
        "setCurrentLottery:", "p_receiveLotteryModel:", "setLotteryModel:",
        "setLotteryConfig:", "setLotteryInfo:", "resetLotteryInfo",
        "checkToShowLotteryResult", "receivedLotteryEndForResult:", "setLotteryDrawTime:",
        "getCurrentLotteryRemainTime",
    };
    const NSUInteger critN = sizeof(kCrit) / sizeof(kCrit[0]);
    NSUInteger critHit = 0;

    for (unsigned int i = 0; i < count; i++) {
        Class c = classes[i];
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        for (unsigned int j = 0; j < mc; j++) {
            SEL sel = method_getName(ms[j]);
            const char *sn = sel_getName(sel);
            BOOL isCrit = NO;
            for (NSUInteger k = 0; k < critN; k++) {
                if (strcmp(sn, kCrit[k]) == 0) { isCrit = YES; break; }
            }
            if (!isCrit) continue;
            SFKind kind;
            if (!sf_selMatches(sel, &kind)) continue;
            NSString *key = [NSString stringWithFormat:@"%s:%s", class_getName(c), sn];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            if (kind == SFKindJoin || kind == SFKindOpen) {
                NSString *cn = [NSString stringWithUTF8String:class_getName(c)];
                if (![g_joinClassNames containsObject:cn]) [g_joinClassNames addObject:cn];
            }
            sf_hookOne(c, ms[j], kind);
            critHit++;
        }
        if (ms) free(ms);
    }
    if (critHit > 0) sf_log(@"[CRIT] 第二遍补钩 %lu 处（不看类名）", (unsigned long)critHit);

    free(classes);

    sf_log(@"挂钩 %lu 个方法，参与类 %lu 个",
           (unsigned long)g_hookLog.count, (unsigned long)g_joinClassNames.count);
    for (NSString *s in g_hookLog) sf_log(@"  hook %@", s);
}

#pragma mark - 网络层抓包

// 不猜内部 API。抓 App 自己发的真实请求，再复刻它。
// 签名 / token / task_token 全是 App 自己生成的，我们只做重放。

@interface FDCapReq : NSObject
@property (nonatomic, copy) NSString *method;
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSDictionary *headers;
@property (nonatomic, copy) NSData *body;
@property (nonatomic, strong) NSDate *at;
@property (nonatomic, copy) NSData *resp;
@property (nonatomic, assign) NSInteger code;
@end
@implementation FDCapReq
@end

static NSMutableArray<FDCapReq *> *g_reqs;
static FDCapReq *g_joinTpl;              // 被认定为「参与」的请求模板
static BOOL     g_capturing = YES;       // 是否记录请求
static unsigned long g_reqTotal = 0;     // 所有 task 计数（验证钩子是否活着）
static unsigned long g_reqMatched = 0;   // 命中关键词的

static NSData *sf_bodyOf(NSURLRequest *req) {
    if (req.HTTPBody) return req.HTTPBody;
    NSInputStream *st = req.HTTPBodyStream;
    if (!st) return nil;
    [st open];
    NSMutableData *d = [NSMutableData new];
    uint8_t buf[8192];
    while (st.hasBytesAvailable) {
        NSInteger n = [st read:buf maxLength:sizeof(buf)];
        if (n <= 0) break;
        [d appendBytes:buf length:(NSUInteger)n];
    }
    [st close];
    return d.length ? d : nil;
}

// URL 命中参与语义才记录/认定
static BOOL sf_urlLooksJoin(NSString *url) {
    if (!url.length) return NO;
    NSString *u = url.lowercaseString;
    static const char *kws[] = {
        "join", "apply", "participat", "receive", "grab", "fudai",
        "lottery", "luckybag", "lucky", "benefit", "award"
    };
    for (size_t i = 0; i < sizeof(kws)/sizeof(kws[0]); i++) {
        if (strstr(u.UTF8String, kws[i])) return YES;
    }
    return NO;
}

// 强参与语义（比上面更窄，用于挑模板）
static BOOL sf_urlIsJoinAction(NSString *url) {
    if (!url.length) return NO;
    NSString *u = url.lowercaseString;
    static const char *kws[] = {
        "join", "apply", "participat", "grab", "receive", "checkin", "collect"
    };
    for (size_t i = 0; i < sizeof(kws)/sizeof(kws[0]); i++) {
        if (strstr(u.UTF8String, kws[i])) return YES;
    }
    return NO;
}

static void sf_netRecord(FDCapReq *rec) {
    if (!g_capturing || !rec) return;
    @synchronized (g_reqs ?: (g_reqs = [NSMutableArray new])) {
        [g_reqs addObject:rec];
        if (g_reqs.count > 300) [g_reqs removeObjectAtIndex:0];
    }
    BOOL strong = sf_urlIsJoinAction(rec.url);
    NSString *bodyStr = rec.body.length
        ? [[NSString alloc] initWithData:rec.body encoding:NSUTF8StringEncoding] ?: @"<binary>"
        : @"-";
    if (bodyStr.length > 400) bodyStr = [[bodyStr substringToIndex:400] stringByAppendingString:@"…"];

    sf_log(@"[NET] %lu %@ %@ -> %ld | body=%@",
           (unsigned long)g_reqs.count, rec.method, rec.url, (long)rec.code, bodyStr);
    if (strong) {
        g_joinTpl = rec;
        sf_log(@"[NET] ★ 捕获参与请求模板，可用于复刻");
    }
}

#pragma mark - UI 识别 + 模拟点击

// 扫视图树，找文字命中关键词的元素（UILabel.text + accessibilityLabel 都查）
static UIView *sf_scanText(UIView *root, NSArray<NSString *> *keys) {
    if (!root) return nil;
    if (sf_isOverlayView(root)) return nil;   // 绝不扫自己的浮球/面板
    NSString *t = nil;
    if ([root isKindOfClass:[UILabel class]]) t = ((UILabel *)root).text;
    if (!t.length) t = root.accessibilityLabel;
    if (t.length) {
        for (NSString *k in keys) {
            if ([t rangeOfString:k].location != NSNotFound) return root;
        }
    }
    for (UIView *s in root.subviews) {
        UIView *hit = sf_scanText(s, keys);
        if (hit) return hit;
    }
    return nil;
}

// 向上找可点击的祖先（UIControl 优先）
static UIView *sf_clickTarget(UIView *v) {
    for (UIView *cur = v; cur; cur = cur.superview) {
        if ([cur isKindOfClass:[UIControl class]]) return cur;
        if (cur.gestureRecognizers.count) return cur;
    }
    return v;
}

// 模拟点击：UIControl → 手势 target/action → 兄弟 UIButton
// ===== IOHIDEvent 系统级点击（iOS 版 adb input tap）=====
static void sf_enqueueHID(IOHIDEventRef ev) {
    SEL enq = NSSelectorFromString(@"_enqueueHIDEvent:");
    if (![UIApplication.sharedApplication respondsToSelector:enq]) {
        enq = NSSelectorFromString(@"_handleHIDEvent:");
    }
    if (![UIApplication.sharedApplication respondsToSelector:enq]) {
        sf_log(@"[HID] UIApplication 无 HID 入队方法");
        return;
    }
    @try { ((void (*)(id, SEL, IOHIDEventRef))objc_msgSend)(UIApplication.sharedApplication, enq, ev); }
    @catch (__unused NSException *e) { }
}

static BOOL sf_hidTap(CGFloat x, CGFloat y) {
    static NSTimeInterval last = 0;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - last < 1.5) return NO;   // 1.5 秒冷却
    last = now;

    IOHIDEventRef down = IOHIDEventCreateDigitizerEvent(
        kCFAllocatorDefault, mach_absolute_time(), kIOHIDDigitizerHandType,
        0, 2, kIOHIDDigitizerMaskRangeTouch, 0,
        x, y, 0, 1.0, 0, true, true, 0);
    if (!down) { sf_log(@"[HID] 创建 down 事件失败"); return NO; }
    IOHIDEventSetIntegerValue(down, kIOHIDEventFieldDigitizerIsDisplayIntegrated, 1);
    sf_enqueueHID(down);
    CFRelease(down);
    sf_log(@"[HID] down @ (%.0f,%.0f)", x, y);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.03 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        IOHIDEventRef up = IOHIDEventCreateDigitizerEvent(
            kCFAllocatorDefault, mach_absolute_time(), kIOHIDDigitizerHandType,
            0, 2, kIOHIDDigitizerMaskRangeTouch, 0,
            x, y, 0, 0, 0, false, false, 0);
        if (!up) return;
        IOHIDEventSetIntegerValue(up, kIOHIDEventFieldDigitizerIsDisplayIntegrated, 1);
        sf_enqueueHID(up);
        CFRelease(up);
        sf_log(@"[HID] up");
    });
    return YES;
}

static BOOL sf_tapView(UIView *v) {
    if (!v) return NO;

    // 1. UIControl
    UIView *tgt = sf_clickTarget(v);
    if ([tgt isKindOfClass:[UIControl class]]) {
        [(UIControl *)tgt sendActionsForControlEvents:UIControlEventTouchUpInside];
        sf_log(@"[UI] 点击(UIControl) → %@", NSStringFromClass([tgt class]));
        return YES;
    }

    // 2. 手势 target/action（KVC 取私有 _targets）
    for (UIView *cur = v; cur; cur = cur.superview) {
        for (UIGestureRecognizer *gr in cur.gestureRecognizers) {
            if (!gr.enabled) continue;
            NSArray *tgs = nil;
            @try { tgs = [gr valueForKey:@"targets"]; } @catch (__unused NSException *e) { }
            for (id tg in tgs) {
                id target = nil; SEL sel = NULL;
                @try { target = [tg valueForKey:@"target"]; } @catch (__unused NSException *e) { }
                @try {
                    id a = [tg valueForKey:@"action"];
                    if ([a isKindOfClass:[NSValue class]]) sel = [a pointerValue];
                    else if ([a isKindOfClass:[NSString class]]) sel = NSSelectorFromString(a);
                } @catch (__unused NSException *e) { }
                if (target && sel && [target respondsToSelector:sel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(target, sel, gr);
                    sf_log(@"[UI] 点击(手势) → %@ %@", NSStringFromClass([target class]), NSStringFromSelector(sel));
                    return YES;
                }
            }
        }
    }

    // 3. 同级/祖先里的 UIButton
    UIView *scope = v.superview ?: v;
    NSMutableArray *btns = [NSMutableArray new];
    sf_collect(scope, btns, [UIButton class]);
    for (UIButton *b in btns) {
        NSString *t = b.currentTitle ?: b.titleLabel.text ?: @"";
        if (!b.hidden && b.enabled && b.alpha > 0.1 && t.length) {
            [b sendActionsForControlEvents:UIControlEventTouchUpInside];
            sf_log(@"[UI] 点击(邻近按钮) → %@", t);
            return YES;
        }
    }

    // 4. IOHIDEvent 系统级点击（= iOS 的 adb input tap，穿一切 UI 框架）
    {
        CGPoint pt = [v.superview convertPoint:v.center toView:nil];
        sf_log(@"[UI] 尝试 IOHIDEvent 系统点击 @ (%.0f,%.0f) 目标=%@",
               pt.x, pt.y, NSStringFromClass([v class]));
        if (sf_hidTap(pt.x, pt.y)) return YES;
    }

    // 5. 无障碍激活
    sf_log(@"[UI] 尝试无障碍激活 class=%@", NSStringFromClass([v class]));
    if (sf_accessibilityTap(v)) return YES;

    // 6. 表格 cell 程序化点击（兜底）
    if (sf_selectInTableView(v)) return YES;

    // 7. 诊断祖先链
    sf_logAncestors(v);

    // 6. 直接 touchesBegan/Ended（不进系统队列，安全但可能无效）
    if (sf_directTouches(v)) {
        sf_log(@"[UI] 直接 touches 已发（可能无效）");
        return YES;
    }

    sf_log(@"[UI] 所有点击方式均失败 class=%@", NSStringFromClass([v class]));
    return NO;
}

// 收集子树里所有指定类
static void sf_collect(UIView *root, NSMutableArray *out, Class cls) {
    if (!root) return;
    if ([root isKindOfClass:cls]) [out addObject:root];
    for (UIView *s in root.subviews) sf_collect(s, out, cls);
}

// 捞一遍当前界面文字（诊断用）
// 是否真的在全屏直播间：底部 tab bar 还在 = 在信息流/首页，不在直播间
static BOOL sf_inLiveRoom(UIWindow *w) {
    if (!w) return NO;
    NSMutableArray *tabs = [NSMutableArray new];
    sf_collect(w, tabs, [UITabBar class]);
    for (UITabBar *t in tabs) {
        if (!t.hidden && t.alpha > 0.1 && t.window == w) return NO;
    }
    return YES;
}

static NSString *sf_windowTextDump(UIWindow *w) {
    NSMutableArray *labels = [NSMutableArray new];
    sf_collect(w, labels, [UILabel class]);
    NSMutableString *m = [NSMutableString new];
    for (UILabel *l in labels) {
        if (sf_isOverlayView(l)) continue;
        if (!l.text.length || l.hidden || l.alpha <= 0.1) continue;
        if (l.window != w) continue;
        CGRect inWin = [l convertRect:l.bounds toView:w];
        if (!CGRectIntersectsRect(inWin, w.bounds)) continue;
        [m appendFormat:@"%@ | ", l.text];
        if (m.length > 600) break;
    }
    return m.length ? m : @"(无可读文字)";
}


// 主流程：识别左上角福袋入口 → 点开 → 点参与
static BOOL sf_tryUIClick(void) {
    UIWindow *w = SFKeyWindow();
    if (!w) return NO;

    // 1. 找福袋入口
    UIView *badge = sf_scanText(w, @[@"福袋免费抽", @"免费抽福袋", @"免费抽", @"抽福袋", @"幸运抽"]);
    if (!badge) {
        sf_log(@"[UI] 未识别到福袋入口");
        return NO;
    }
    CGRect f = [badge.superview convertRect:badge.frame toView:nil];
    sf_log(@"[UI] 识别福袋入口 class=%@ text=%@ frame=(%.0f,%.0f,%.0f,%.0f)",
           NSStringFromClass([badge class]),
           [badge isKindOfClass:[UILabel class]] ? ((UILabel *)badge).text : (badge.accessibilityLabel ?: @"-"),
           f.origin.x, f.origin.y, f.size.width, f.size.height);

    // 2. 点开面板
    if (!sf_tapView(badge)) return NO;

    // 3. 等面板起来
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (g_frozen) return;

        // 4. 找参与按钮
        NSArray *joinKeys = @[@"参与", @"抢福袋", @"立即参与", @"参与抽奖", @"点击参与", @"马上参与"];
        UIView *btn = sf_scanText(SFKeyWindow(), joinKeys);
        if (btn) {
            CGRect bf = [btn.superview convertRect:btn.frame toView:nil];
            sf_log(@"[UI] 识别参与按钮 class=%@ text=%@ frame=(%.0f,%.0f,%.0f,%.0f)",
                   NSStringFromClass([btn class]),
                   [btn isKindOfClass:[UILabel class]] ? ((UILabel *)btn).text : (btn.accessibilityLabel ?: @"-"),
                   bf.origin.x, bf.origin.y, bf.size.width, bf.size.height);
            if (sf_tapView(btn)) {
                sf_log(@"[UI] 已点击参与");
                [SFOverlay updateStatus:@"已点击参与"];
                g_joined = YES;
                g_lastJoinAt = [NSDate date];
                g_joinedLockUntil = [[NSDate date] timeIntervalSince1970] + 120;  // 成功锁 2 分钟
                return;
            }
        }

        // 5. 没找到参与按钮 —— 把面板文字全打出来做诊断
        sf_log(@"[UI] 面板上未找到参与按钮，当前界面文字：%@", sf_windowTextDump(SFKeyWindow()));
    });
    return YES;
}


// ===== 合成真实触摸：能点 Lynx / 自绘控件 =====
// Lynx 面板没有 UIControl、没有手势，只能靠合成 UITouch + UIEvent 走 sendEvent。

static void sf_kvcSet(id obj, NSArray<NSString *> *keys, id val) {
    for (NSString *k in keys) {
        @try { [obj setValue:val forKey:k]; return; } @catch (__unused NSException *e) { }
    }
}

static UIEvent *sf_newTouchEvent(void) {
    SEL sel = NSSelectorFromString(@"_touchesEvent");
    if ([UIApplication.sharedApplication respondsToSelector:sel]) {
        return ((id (*)(id, SEL))objc_msgSend)(UIApplication.sharedApplication, sel);
    }
    return nil;
}

static UITouch *sf_makeTouch(UIWindow *win, UIView *view, CGPoint pt, NSUInteger phase) {
    UITouch *t = [[UITouch alloc] init];
    sf_kvcSet(t, @[@"view", @"_view"], view);
    sf_kvcSet(t, @[@"window", @"_window"], win);
    sf_kvcSet(t, @[@"tapCount", @"_tapCount"], @(1));
    NSValue *loc = [NSValue valueWithCGPoint:pt];
    sf_kvcSet(t, @[@"locationInWindow", @"_locationInWindow"], loc);
    sf_kvcSet(t, @[@"previousLocationInWindow", @"_previousLocationInWindow"], loc);
    sf_kvcSet(t, @[@"phase", @"_phase"], @(phase));
    sf_kvcSet(t, @[@"timestamp", @"_timestamp"], @([[NSDate date] timeIntervalSince1970]));
    return t;
}

static BOOL sf_sendTouch(UIWindow *win, UIView *view, CGPoint pt, NSUInteger phase) {
    UIEvent *event = sf_newTouchEvent();
    if (!event) return NO;
    UITouch *touch = sf_makeTouch(win, view, pt, phase);
    SEL addSel = NSSelectorFromString(@"_addTouch:forDelayedDelivery:");
    if ([event respondsToSelector:addSel]) {
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(event, addSel, touch, NO);
    }
    [UIApplication.sharedApplication sendEvent:event];
    return YES;
}

// 合成一次完整点击（began → ended）
static BOOL sf_synthTap(UIView *v) {
    if (!v) return NO;
    UIWindow *win = v.window;
    if (!win) return NO;

    CGPoint pt = [v.superview convertPoint:v.center toView:nil];
    sf_log(@"[UI] 合成触摸 @ (%.0f,%.0f) 目标=%@", pt.x, pt.y, NSStringFromClass([v class]));

    BOOL ok = sf_sendTouch(win, v, pt, 0);   // began
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        sf_sendTouch(win, v, pt, 3);         // ended
        sf_log(@"[UI] 合成触摸结束");
    });
    return ok;
}

// 直接调 touchesBegan/Ended（某些引擎吃这一套）
static BOOL sf_directTouches(UIView *v) {
    if (!v) return NO;
    UIWindow *win = v.window;
    if (!win) return NO;
    CGPoint pt = [v.superview convertPoint:v.center toView:nil];
    UIEvent *event = sf_newTouchEvent();
    if (!event) return NO;

    UITouch *t1 = sf_makeTouch(win, v, pt, 0);
    UITouch *t2 = sf_makeTouch(win, v, pt, 3);
    NSSet *s1 = [NSSet setWithObject:t1];
    NSSet *s2 = [NSSet setWithObject:t2];
    @try { [v touchesBegan:s1 withEvent:event]; } @catch (__unused NSException *e) { }
    @try { [v touchesEnded:s2 withEvent:event]; } @catch (__unused NSException *e) { }
    sf_log(@"[UI] 直接 touchesBegan/Ended 已发");
    return YES;
}


// ===== 安全的非原生点击 =====
// 不再用 sendEvent 注入触摸（会把输入队列搞死）。
// 改用 accessibilityActivate —— 不碰系统事件队列，安全。

static BOOL sf_accessibilityTap(UIView *v) {
    for (UIView *cur = v; cur; cur = cur.superview) {
        if ([cur respondsToSelector:@selector(accessibilityActivate)]) {
            @try {
                BOOL ok = [cur accessibilityActivate];
                if (ok) {
                    sf_log(@"[UI] 无障碍激活成功 → %@", NSStringFromClass([cur class]));
                    return YES;
                }
            } @catch (__unused NSException *e) { }
        }
    }
    return NO;
}

// 打印祖先链 + 可疑方法名，帮我们找 Lynx 的点击入口
static void sf_logAncestors(UIView *v) {
    NSMutableString *m = [NSMutableString new];
    int depth = 0;
    for (UIView *cur = v; cur && depth < 12; cur = cur.superview, depth++) {
        [m appendFormat:@"%@ <- ", NSStringFromClass([cur class])];
    }
    sf_log(@"[UI] 祖先链: %@", m);

    // 在祖先里找含 tap/click/touch/handle 的方法
    for (UIView *cur = v; cur; cur = cur.superview) {
        Class c = [cur class];
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        NSMutableString *hits = [NSMutableString new];
        for (unsigned int i = 0; i < mc; i++) {
            NSString *sn = NSStringFromSelector(method_getName(ms[i]));
            NSString *low = sn.lowercaseString;
            if ([low containsString:@"tap"] || [low containsString:@"click"] ||
                [low containsString:@"touch"] || [low containsString:@"handle"] ||
                [low containsString:@"onclick"]) {
                [hits appendFormat:@"%@ ", sn];
            }
        }
        if (ms) free(ms);
        if (hits.length) {
            sf_log(@"[UI] %@ 可疑方法: %@", NSStringFromClass(c), hits);
        }
    }
}


// ===== 表格 cell 程序化点击 =====
// 福袋入口在 UITableViewCell 里（IESLiveShortTouchActionCell）。
// 调用 table 的 delegate didSelectRowAtIndexPath 最安全、最接近真实点击。
static BOOL sf_selectInTableView(UIView *v) {
    UITableView *tv = nil;
    UITableViewCell *cell = nil;

    for (UIView *cur = v; cur; cur = cur.superview) {
        if (!cell && [cur isKindOfClass:[UITableViewCell class]]) {
            cell = (UITableViewCell *)cur;
        }
        if ([cur isKindOfClass:[UITableView class]]) {
            tv = (UITableView *)cur;
            break;
        }
    }
    if (!tv) return NO;

    NSIndexPath *ip = nil;
    if (cell) ip = [tv indexPathForCell:cell];
    if (!ip) {
        sf_log(@"[UI] 找到 UITableView 但没有 cell/indexPath");
        return NO;
    }

    id del = tv.delegate;
    sf_log(@"[UI] 表格委托 %@ indexPath=(%ld,%ld)",
           del ? NSStringFromClass([del class]) : @"nil",
           (long)ip.section, (long)ip.row);

    // 1. delegate didSelect
    if (del && [del respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) {
        @try {
            [del tableView:tv didSelectRowAtIndexPath:ip];
            sf_log(@"[UI] 已调用 didSelectRowAtIndexPath");
            return YES;
        } @catch (__unused NSException *e) { }
    }

    // 2. 先 select 再触发
    @try {
        [tv selectRowAtIndexPath:ip animated:NO scrollPosition:UITableViewScrollPositionNone];
        if ([del respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) {
            [del tableView:tv didSelectRowAtIndexPath:ip];
            sf_log(@"[UI] 已 select+didSelect");
            return YES;
        }
    } @catch (__unused NSException *e) { }

    return NO;
}


// ===== 坐标点击（按键精灵式）：识别文字 → 拿坐标 → 在坐标上点 =====
// 关键：began 和 ended 必须用同一个 UIEvent + 同一个 UITouch，只改 phase。
// 上次卡死就是因为 ended 用了新 event/touch，系统以为手指一直没松开。

static NSTimeInterval g_lastCoordTap = 0;   // 坐标点击冷却，防连环卡死

static BOOL sf_coordinateTap(UIView *v) {
    if (!v || !v.window) return NO;

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - g_lastCoordTap < 5.0) return NO;   // 5 秒内只点一次
    g_lastCoordTap = now;

    UIWindow *win = v.window;
    CGPoint pt = [v.superview convertPoint:v.center toView:nil];

    // 关键：触摸要投给 hitTest 命中的视图（真正接收触摸的容器，通常是 LynxView），
    // 不是文字那个 LynxTextView —— 后者不处理触摸。
    UIView *hit = [win hitTest:pt withEvent:nil] ?: v;
    sf_log(@"[UI] 坐标点击 @ (%.0f,%.0f) 文字=%@ 命中=%@",
           pt.x, pt.y, NSStringFromClass([v class]), NSStringFromClass([hit class]));

    UIEvent *event = sf_newTouchEvent();
    if (!event) { sf_log(@"[UI] 拿不到 _touchesEvent"); return NO; }

    UITouch *touch = sf_makeTouch(win, hit, pt, 0);   // began
    SEL addSel = NSSelectorFromString(@"_addTouch:forDelayedDelivery:");
    if ([event respondsToSelector:addSel]) {
        @try { ((void (*)(id, SEL, id, BOOL))objc_msgSend)(event, addSel, touch, NO); }
        @catch (__unused NSException *e) { }
    }
    [UIApplication.sharedApplication sendEvent:event];

    // 同一 touch 改 ended，同一 event 再发 —— 配对，不会卡输入
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            [touch setValue:@(3) forKey:@"phase"];   // ended
            [UIApplication.sharedApplication sendEvent:event];
            sf_log(@"[UI] 坐标点击结束（ended）");
        } @catch (__unused NSException *e) { }
    });
    return YES;
}


// ===== 彩票容器判定：只有处在真福袋容器里的「免费抽」才算数 =====
// 首页/活动页里零散的「免费抽」文字不算，避免误匹配。
static BOOL sf_inLotteryContext(UIView *v) {
    for (UIView *cur = v; cur; cur = cur.superview) {
        NSString *cn = NSStringFromClass([cur class]);
        if ([cn containsString:@"ShortTouch"] ||
            [cn containsString:@"Lottery"] ||
            [cn containsString:@"LuckyBag"] ||
            [cn containsString:@"AnnieXCard"] ||
            [cn containsString:@"Fudai"] ||
            [cn containsString:@"LynxItem"] ||
            [cn containsString:@"LiveLottery"]) {
            return YES;
        }
    }
    return NO;
}

// 打出命中元素的祖先链（前 8 层），判断它在哪个容器
static NSString *sf_ancestorSig(UIView *v, int depth) {
    NSMutableString *m = [NSMutableString new];
    int d = 0;
    for (UIView *cur = v; cur && d < depth; cur = cur.superview, d++) {
        [m appendFormat:@"%@<-", NSStringFromClass([cur class])];
    }
    return m;
}

#pragma mark - task 请求捕获

// 不管 task 用哪个变体创建，最终都要 resume。在这里抓最全。
static void sf_onTaskResume(id task) {
    if (!g_capturing || !task) return;
    NSURLRequest *req = nil;
    if ([task isKindOfClass:[NSURLSessionTask class]]) {
        NSURLSessionTask *t = (NSURLSessionTask *)task;
        req = t.originalRequest ?: t.currentRequest;
    }
    if (![req isKindOfClass:[NSURLRequest class]]) return;

    NSString *url = req.URL.absoluteString ?: @"";
    @synchronized ([NSURLSession class]) {
        g_reqTotal++;
        if (url.length && sf_urlLooksJoin(url)) {
            g_reqMatched++;
            if (sf_urlIsJoinAction(url)) {
                FDCapReq *rec = [FDCapReq new];
                rec.method  = req.HTTPMethod;
                rec.url     = url;
                rec.headers = req.allHTTPHeaderFields;
                rec.body    = sf_bodyOf(req);
                rec.at      = [NSDate date];
                g_joinTpl = rec;
                sf_log(@"[NET] ★ 捕获参与请求模板 → %@", url);
            }
        }
        if (g_reqTotal == 1 || g_reqTotal == 5 || g_reqTotal == 20 ||
            g_reqTotal == 50 || g_reqTotal == 100 || g_reqTotal == 200 ||
            g_reqTotal % 500 == 0) {
            sf_log(@"[NET] 会话活动 total=%lu matched=%lu tpl=%@",
                   (unsigned long)g_reqTotal, (unsigned long)g_reqMatched,
                   g_joinTpl ? @"有" : @"无");
        }
    }
}

#pragma mark - 子类全覆盖挂钩

// 钩父类抓不到子类 override —— 和之前 ObjC 方法漏钩是同一个坑。
// 枚举 NSURLSessionTask 的所有子类，谁自己定义了 resume 就钩谁。
// 用 block + method_setImplementation，不用 exchange，避免污染共享条目。
static NSUInteger sf_hookTaskResumeEverywhere(void) {
    NSMutableArray *targets = [NSMutableArray new];
    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    Class base = [NSURLSessionTask class];

    for (unsigned int i = 0; i < count; i++) {
        Class c = classes[i];
        BOOL isTask = NO;
        for (Class p = c; p; p = class_getSuperclass(p)) {
            if (p == base) { isTask = YES; break; }
        }
        if (!isTask) continue;

        // 只钩「自己定义了 resume」的类 —— 钩继承来的方法会改到父类
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        for (unsigned int j = 0; j < mc; j++) {
            if (sel_isEqual(method_getName(ms[j]), @selector(resume))) {
                [targets addObject:c];
                break;
            }
        }
        if (ms) free(ms);
    }
    free(classes);

    NSUInteger hooked = 0;
    for (Class c in targets) {
        Method rm = class_getInstanceMethod(c, @selector(resume));
        if (!rm) continue;
        IMP orig = method_getImplementation(rm);
        SEL sel = @selector(resume);
        IMP newImp = imp_implementationWithBlock(^(id self) {
            sf_onTaskResume(self);
            if (orig) ((void (*)(id, SEL))orig)(self, sel);
        });
        method_setImplementation(rm, newImp);
        hooked++;
        sf_log(@"[NET] hooked resume on %s", class_getName(c));
    }
    return hooked;
}

// NSURLSession 的 dataTask 变体也全类钩，用于记录返回体
static void sf_onDataTask(NSURLRequest *req, NSData *resp, NSInteger code) {
    if (!g_capturing || !req) return;
    NSString *url = req.URL.absoluteString ?: @"";
    if (!sf_urlLooksJoin(url)) return;

    FDCapReq *rec = [FDCapReq new];
    rec.method  = req.HTTPMethod;
    rec.url     = url;
    rec.headers = req.allHTTPHeaderFields;
    rec.body    = sf_bodyOf(req);
    rec.at      = [NSDate date];
    rec.resp    = resp;
    rec.code    = code;

    NSString *bodyStr = rec.body.length
        ? [[NSString alloc] initWithData:rec.body encoding:NSUTF8StringEncoding] ?: @"<binary>"
        : @"-";
    if (bodyStr.length > 400) bodyStr = [[bodyStr substringToIndex:400] stringByAppendingString:@"…"];
    NSString *respStr = resp.length
        ? [[NSString alloc] initWithData:resp encoding:NSUTF8StringEncoding] ?: @"<binary>"
        : @"-";
    if (respStr.length > 300) respStr = [[respStr substringToIndex:300] stringByAppendingString:@"…"];

    sf_log(@"[NET] %@ %@ -> %ld | body=%@ | resp=%@",
           rec.method, url, (long)code, bodyStr, respStr);
    if (sf_urlIsJoinAction(url)) {
        g_joinTpl = rec;
        sf_log(@"[NET] ★ 捕获参与请求模板 → %@", url);
    }
}

static NSUInteger sf_hookDataTaskEverywhere(void) {
    NSMutableArray *targets = [NSMutableArray new];
    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    Class base = [NSURLSession class];
    SEL sel = @selector(dataTaskWithRequest:completionHandler:);

    for (unsigned int i = 0; i < count; i++) {
        Class c = classes[i];
        BOOL isSess = NO;
        for (Class p = c; p; p = class_getSuperclass(p)) {
            if (p == base) { isSess = YES; break; }
        }
        if (!isSess) continue;
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        for (unsigned int j = 0; j < mc; j++) {
            if (sel_isEqual(method_getName(ms[j]), sel)) {
                [targets addObject:c];
                break;
            }
        }
        if (ms) free(ms);
    }
    free(classes);

    typedef NSURLSessionDataTask *(*Fn)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *));
    NSUInteger hooked = 0;
    for (Class c in targets) {
        Method m = class_getInstanceMethod(c, sel);
        if (!m) continue;
        IMP orig = method_getImplementation(m);
        IMP newImp = imp_implementationWithBlock(^NSURLSessionDataTask *(id self, NSURLRequest *req,
                                                  void (^h)(NSData *, NSURLResponse *, NSError *)) {
            void (^wrap)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *r, NSError *e) {
                NSInteger code = 0;
                if ([r isKindOfClass:[NSHTTPURLResponse class]]) code = ((NSHTTPURLResponse *)r).statusCode;
                sf_onDataTask(req, d, code);
                if (h) h(d, r, e);
            };
            return ((Fn)orig)(self, sel, req, wrap);
        });
        method_setImplementation(m, newImp);
        hooked++;
        sf_log(@"[NET] hooked dataTask on %s", class_getName(c));
    }
    return hooked;
}

// ===== 绕过抖音的注入触摸检测 =====
// UIView._acceptsInauthenticTouches 返回 NO 时，所有合成/注入触摸都会被丢弃。
// 强制让它返回 YES。
static BOOL sf_acceptsInauthenticTouches(id self, SEL _cmd) { return YES; }

static void sf_installAuthTouchBypass(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SEL sel = NSSelectorFromString(@"_acceptsInauthenticTouches");
        Method m = class_getInstanceMethod([UIView class], sel);
        if (m) {
            method_setImplementation(m, (IMP)sf_acceptsInauthenticTouches);
            sf_log(@"[HID] 已放开 _acceptsInauthenticTouches（接受注入触摸）");
        } else {
            sf_log(@"[HID] 本版本 UIView 无 _acceptsInauthenticTouches");
        }
    });
}

static void sf_installNetworkTap(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_reqs = [NSMutableArray new];
        NSUInteger n1 = sf_hookTaskResumeEverywhere();
        NSUInteger n2 = sf_hookDataTaskEverywhere();
        sf_log(@"[NET] 网络抓包已安装 resume=%lu dataTask=%lu",
               (unsigned long)n1, (unsigned long)n2);
        if (n1 == 0 && n2 == 0) {
            sf_log(@"[NET] 未找到任何可钩的 task/session 方法 —— 可能不是 NSURLSession 栈");
        }
    });
}

#pragma mark - 复刻引擎

// 用捕获的模板重放参与请求。body 里的 lotteryId/room_id 自动替换为当前值。
static NSMutableDictionary *sf_bodyParams(NSData *body) {
    NSMutableDictionary *out = [NSMutableDictionary new];
    if (!body.length) return out;
    NSString *s = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
    if (!s.length) return out;
    // JSON?
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if ([j isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in j) {
            id v = j[k];
            if ([v isKindOfClass:[NSString class]] || [v isKindOfClass:[NSNumber class]]) {
                out[k] = [v description];
            }
        }
        out[@"__format"] = @"json";
        return out;
    }
    // form-urlencoded
    for (NSString *pair in [s componentsSeparatedByString:@"&"]) {
        NSRange r = [pair rangeOfString:@"="];
        if (r.location == NSNotFound) continue;
        NSString *k = [[pair substringToIndex:r.location] stringByRemovingPercentEncoding] ?: @"";
        NSString *v = [[pair substringFromIndex:r.location + 1] stringByRemovingPercentEncoding] ?: @"";
        if (k.length) out[k] = v;
    }
    out[@"__format"] = @"form";
    return out;
}

static NSData *sf_encodeBody(NSDictionary *p) {
    NSString *fmt = p[@"__format"] ?: @"form";
    if ([fmt isEqualToString:@"json"]) {
        NSMutableDictionary *j = [p mutableCopy];
        [j removeObjectForKey:@"__format"];
        return [NSJSONSerialization dataWithJSONObject:j options:0 error:nil];
    }
    NSMutableArray *parts = [NSMutableArray new];
    for (NSString *k in p) {
        if ([k isEqualToString:@"__format"]) continue;
        NSString *v = [p[k] description] ?: @"";
        NSString *ek = [k stringByAddingPercentEncodingWithAllowedCharacters:
                        [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"]];
        NSString *ev = [v stringByAddingPercentEncodingWithAllowedCharacters:
                        [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"]];
        [parts addObject:[NSString stringWithFormat:@"%@=%@", ek, ev]];
    }
    return [[parts componentsJoinedByString:@"&"] dataUsingEncoding:NSUTF8StringEncoding];
}

static BOOL sf_haveJoinTemplate(void) {
    return g_joinTpl != nil && g_joinTpl.url.length > 0;
}

static BOOL sf_replayJoin(void) {
    FDCapReq *t = g_joinTpl;
    if (!t || !t.url.length) {
        sf_log(@"[REPLAY] 无参与请求模板，无法复刻（先手动点一次参加）");
        return NO;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:t.url]];
    req.HTTPMethod = t.method.length ? t.method : @"POST";
    req.timeoutInterval = 15;

    for (NSString *k in t.headers) {
        if ([k.lowercaseString isEqualToString:@"content-length"]) continue;
        [req setValue:t.headers[k] forHTTPHeaderField:k];
    }

    // body 参数替换：lotteryId / room_id / anchor 等换成当前值
    NSMutableDictionary *p = sf_bodyParams(t.body);
    if (p.count > 1) {
        if (g_lotteryId.length) {
            for (NSString *k in @[@"lotteryId", @"lottery_id", @"lotteryID", @"id", @"idStr", @"activityId"]) {
                if (p[k]) p[k] = g_lotteryId;
            }
        }
        if (g_roomId.length) {
            for (NSString *k in @[@"roomId", @"room_id", @"roomID"]) {
                if (p[k]) p[k] = g_roomId;
            }
        }
        if (g_anchorId.length) {
            for (NSString *k in @[@"anchorId", @"anchor_id", @"ownerId", @"hostId"]) {
                if (p[k]) p[k] = g_anchorId;
            }
        }
        req.HTTPBody = sf_encodeBody(p);
    } else if (t.body.length) {
        req.HTTPBody = t.body;
    }

    NSString *bodyStr = req.HTTPBody.length
        ? [[NSString alloc] initWithData:req.HTTPBody encoding:NSUTF8StringEncoding] ?: @"<binary>"
        : @"-";
    if (bodyStr.length > 300) bodyStr = [[bodyStr substringToIndex:300] stringByAppendingString:@"…"];
    sf_log(@"[REPLAY] 复刻参与 → %@ %@ | body=%@", req.HTTPMethod, t.url, bodyStr);

    // 复刻本身会被抓包钩子再次记录，属正常
    NSURLSessionDataTask *task = [[NSURLSession sharedSession]
        dataTaskWithRequest:req
          completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
              NSInteger code = 0;
              if ([r isKindOfClass:[NSHTTPURLResponse class]]) code = ((NSHTTPURLResponse *)r).statusCode;
              NSString *resp = d.length ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"";
              if (resp.length > 300) resp = [[resp substringToIndex:300] stringByAppendingString:@"…"];
              if (e) {
                  sf_log(@"[REPLAY] 失败 error=%@", e.localizedDescription);
              } else {
                  sf_log(@"[REPLAY] 返回 %ld | %@", (long)code, resp ?: @"");
              }
          }];
    [task resume];
    return YES;
}

#pragma mark - 调度器

static void sf_onTick(void) {
    if (!g_enabled) return;
    if (sf_is_frozen()) return;

    NSTimeInterval nowTs = [[NSDate date] timeIntervalSince1970];

    // ── 网络心跳：每 10 秒报一次，确认是否走 NSURLSession ──
    static NSTimeInterval lastNetHb = 0;
    if (nowTs - lastNetHb >= 10.0) {
        lastNetHb = nowTs;
        sf_log(@"[NET] 心跳 total=%lu matched=%lu tpl=%@",
               g_reqTotal, g_reqMatched, g_joinTpl ? @"有" : @"无");
    }

    // ── UI 识别：不依赖倒计时。看到福袋入口就点，每 3 秒重试，直到点中参与 ──
    static NSTimeInterval lastScan = 0;
    static NSTimeInterval lastDump = 0;
    static NSTimeInterval lastBadgeTap = 0;
    if (nowTs - lastScan >= 1.0) {
        lastScan = nowTs;

        UIView *badge = sf_scanText(SFKeyWindow(),
            @[@"福袋免费抽", @"免费抽福袋", @"免费抽", @"抽福袋", @"幸运抽"]);
        if (badge && !sf_inLiveRoom(SFKeyWindow())) {
            static BOOL loggedNotRoom = NO;
            if (!loggedNotRoom) { loggedNotRoom = YES;
                sf_log(@"[UI] 在信息流/首页（tab bar 还在），非直播间，不点"); }
            badge = nil;
        }
        if (badge) {
            BOOL okCtx = sf_inLotteryContext(badge);
            static NSString *lastCtxLog = nil;
            NSString *sig = sf_ancestorSig(badge, 6);
            if (!okCtx) {
                // 不在彩票容器里 —— 判为误匹配，不点，只记一次
                if (![sig isEqualToString:lastCtxLog ?: @""]) {
                    lastCtxLog = sig;
                    sf_log(@"[UI] 命中「免费抽」但不在彩票容器，跳过。祖先:%@", sig);
                }
            } else if (nowTs >= g_joinedLockUntil && nowTs - lastBadgeTap >= 3.0) {
                lastBadgeTap = nowTs;
                sf_log(@"[UI] 真福袋入口（容器已验证）→ 尝试点击。祖先:%@", sig);
                if (sf_tryUIClick()) {
                    g_rounds += 1;
                    sf_log(@"第 %ld 轮点击福袋入口", (long)g_rounds);
                }
            }
        } else if (nowTs - lastDump >= 8.0) {
            lastDump = nowTs;
            sf_log(@"[UI] 未见福袋入口，当前文字：%@", sf_windowTextDump(SFKeyWindow()));
        }
    }

    // ── 倒计时逻辑（有数据时用；没有也不影响上面的 UI 点击）──
    __block long long remain = -1;
    sf_onMainSync( ^{
        if (g_remaining >= 0) {
            remain = g_remaining;
        } else if (g_drawTime > 0) {
            remain = g_drawTime - (long long)[[NSDate date] timeIntervalSince1970];
        }
    });

    if (remain < 0) {
        SEL rs = NSSelectorFromString(@"getCurrentLotteryRemainTime");
        NSMutableArray *probes = [NSMutableArray new];
        if (g_model) [probes addObject:g_model];
        for (NSString *cn in @[@"AWELiveCommercialLotteryComponent",
                               @"AWELiveCommercialLotteryFloatingView",
                               @"IESLiveLotteryStore",
                               @"IESLiveLotteryFragment",
                               @"IESLiveLotteryApi"]) {
            Class c = NSClassFromString(cn);
            if (!c) continue;
            for (NSString *sm in @[@"sharedInstance", @"shared", @"sharedManager",
                                   @"manager", @"currentLottery", @"lotteryStore"]) {
                SEL s = NSSelectorFromString(sm);
                if ([c respondsToSelector:s]) {
                    @try {
                        id inst = ((SF_MsgSend0)objc_msgSend)((id)c, s);
                        if (inst && ![probes containsObject:inst]) [probes addObject:inst];
                    } @catch (__unused NSException *e) { }
                }
            }
        }
        for (id probe in probes) {
            if (![probe respondsToSelector:rs]) continue;
            @try {
                NSMethodSignature *ms = [probe methodSignatureForSelector:rs];
                long long got = -1;
                if (ms.methodReturnLength >= 8) {
                    got = ((long long (*)(id, SEL))objc_msgSend)(probe, rs);
                } else if (ms.methodReturnLength == 4) {
                    got = (long long)((int (*)(id, SEL))objc_msgSend)(probe, rs);
                }
                if (got >= 0 && got < 86400) { remain = got; break; }
            } @catch (__unused NSException *e) { }
        }
    }

    if (remain < 0 || remain > 86400) return;

    static long long lastTickShown = -999;
    if (remain != lastTickShown) {
        lastTickShown = remain;
        sf_log(@"[TICK] remain=%lld", remain);
    }
    sf_onMainSync( ^{ g_remaining = remain; });

    // 有倒计时且到阈值：也走 UI 点击（若还没被上面的入口扫描点到）
    if (remain > 0 && remain <= (long long)g_threshold &&
        [[NSDate date] timeIntervalSince1970] >= g_joinedLockUntil) {
        sf_log(@"触发参与（剩余 %lld 秒 <= 阈值 %ld）", remain, (long)g_threshold);
        if (sf_tryUIClick()) {
            g_joined = YES;
            g_lastJoinAt = [NSDate date];
            g_joinedLockUntil = nowTs + 360;
            g_rounds += 1;
            sf_log(@"第 %ld 轮参与（倒计时触发）", (long)g_rounds);
        }
    }
}


static void sf_startTimer(void) {
    static dispatch_source_t src;
    if (src) return;
    src = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                 dispatch_get_main_queue());
    dispatch_source_set_timer(src, dispatch_time(DISPATCH_TIME_NOW, 0),
                              (uint64_t)NSEC_PER_SEC, (uint64_t)(NSEC_PER_SEC / 10));
    dispatch_source_set_event_handler(src, ^{ sf_onTick(); });
    dispatch_resume(src);
    sf_log(@"调度器已启动（每秒检查）");
}

static void sf_stopTimer(void) {
    sf_log(@"调度器停止（冻结/结束）");
}

#pragma mark - 启动

static void sf_boot(void) {
    sf_log(@"===== SuperFudai 启动 =====");
    sf_loadConfig();
    sf_log(@"threshold=%ld cooldown=%ld maxRounds=%ld retryOnLose=%@ freezeOnWin=%@ enabled=%@",
           (long)g_threshold, (long)g_cooldown, (long)g_maxRounds,
           g_retryOnLose ? @"YES" : @"NO",
           g_freezeOnWin ? @"YES" : @"NO",
           g_enabled ? @"ON" : @"OFF");
    if (!g_enabled) { sf_log(@"开关关闭，退出"); return; }

    sf_installHooks();
    sf_installAuthTouchBypass();
    sf_installNetworkTap();
    sf_startTimer();
    sf_log(@"就绪。进直播间开一个超级福袋，看 SF.log");
    [SFOverlay install];
    [SFOverlay updateStatus:@"就绪·等福袋"];
}

// AwemeCore 与主二进制同级依赖，constructor 时它的类未必 realize 完，
// 因此推迟 + 轮询就绪信号。扫描放后台队列，避免拖慢启动。
static void sf_waitAndBoot(int attempt) {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL ready = NO;
        for (NSString *cn in @[@"IESLiveLotteryFloatingView", @"IESLiveLotteryStore",
                               @"IESLiveLotteryApi", @"AWELiveCommercialLotteryComponent",
                               @"IESLiveLuckyBagStore", @"AWELiveLotteryManager"]) {
            if (NSClassFromString(cn)) { ready = YES; break; }
        }
        if (!ready && attempt <= 60) {
            if (attempt % 10 == 0) sf_log(@"福袋类未就绪，已等 %d 轮", attempt);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ sf_waitAndBoot(attempt + 1); });
            return;
        }
        if (!ready) sf_log(@"[!] 等待超时，直接扫描");
        sf_log(@"类就绪（等了 %d 轮），后台安装 hook", attempt);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ sf_boot(); });
    });
}

__attribute__((constructor))
static void sf_init(void) {
    sf_log(@"dylib 已加载");
    sf_waitAndBoot(0);
}

#pragma mark - 调试接口（lldb 可用）

void sf_setThreshold(NSInteger s) { g_threshold = s; }
void sf_setCooldown(NSInteger s)  { g_cooldown = s; }
void sf_setEnabled(BOOL f)        { g_enabled = f; }

void sf_unfreeze(void) {
    g_frozen = NO;
    g_won = NO;
    [UIApplication sharedApplication].idleTimerDisabled = NO;
    sf_armNewRound();
    sf_log(@"手动解冻，继续扫描");
}

NSString *sf_dumpState(void) {
    return [NSString stringWithFormat:
        @"lottery=%@ room=%@ anchor=%@ remain=%lld joined=%d won=%d active=%d frozen=%d rounds=%ld model=%@ join=%@",
        g_lotteryId ?: @"-", g_roomId ?: @"-", g_anchorId ?: @"-",
        g_remaining, (int)g_joined, (int)g_won, (int)g_active, (int)g_frozen,
        (long)g_rounds,
        g_model ? NSStringFromClass([g_model class]) : @"-",
        g_joinSel ? NSStringFromSelector(g_joinSel) : @"-"];
}

// ========================== SFOverlay (内联) ==========================

// SFOverlay.m — 可见状态浮标
// 只做 UI，不碰任何 App 类。挂在 keyWindow 上，不影响福袋面板的命中测试。

#import <UIKit/UIKit.h>


static UILabel   *g_badge;     // 角标
static UIView    *g_panel;     // 展开面板

// 判断某个视图是否属于我们自己的浮球/面板 —— 扫描时必须排除
static BOOL sf_isOverlayView(UIView *v) {
    for (UIView *cur = v; cur; cur = cur.superview) {
        if (cur == g_badge || cur == g_panel) return YES;
    }
    return NO;
}
static BOOL       g_open = NO;
static NSTimer   *g_logTimer = nil;
static NSString  *g_status = @"待机";
static NSInteger  g_thresholdLocal = 60;
static NSInteger  g_cooldownLocal  = 15;
static BOOL       g_enabledLocal   = YES;

// iOS 13+ scene API 取 keyWindow，避开 UIApplication.keyWindow 的 deprecation
static UIWindow *SFKeyWindow(void) {
    UIWindow *fallback = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if (sc.activationState != UISceneActivationStateForegroundActive) continue;
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                if (w.isKeyWindow) return w;
                if (!fallback && !w.hidden && w.alpha > 0.01) fallback = w;
            }
        }
        return fallback;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return UIApplication.sharedApplication.keyWindow ?: UIApplication.sharedApplication.windows.firstObject;
#pragma clang diagnostic pop
}

static void sf_ui(void (^b)(void)) {
    if ([NSThread isMainThread]) b();
    else dispatch_async(dispatch_get_main_queue(), b);
}

static NSString *sf_docPath(NSString *name) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                     NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:name];
}

#pragma mark - 面板部件

static UILabel *mkLabel(NSString *text, UIFont *font, UIColor *color) {
    UILabel *l = [UILabel new];
    l.text = text;
    l.font = font;
    l.textColor = color;
    l.numberOfLines = 0;
    return l;
}

static UIButton *mkButton(NSString *title, UIColor *bg, UIColor *fg, id target, SEL sel) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:fg forState:UIControlStateNormal];
    b.backgroundColor = bg;
    b.layer.cornerRadius = 8;
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [b addTarget:target action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

#pragma mark - 日志尾巴

static NSString *sf_logTail(NSUInteger bytes) {
    NSString *p = sf_docPath(@"SF.log");
    NSData *d = [NSData dataWithContentsOfFile:p];
    if (!d) return @"(SF.log 不存在)";
    if (d.length > bytes) {
        d = [d subdataWithRange:NSMakeRange(d.length - bytes, bytes)];
        // 截断点可能落在中文多字节字符中间，UTF-8 解码会整串失败 → 跳到下一个换行
        NSString *probe = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        if (!probe) {
            const uint8_t *b = (const uint8_t *)d.bytes;
            NSUInteger i = 0;
            while (i < d.length && b[i] != '\n') i++;
            if (i < d.length) d = [d subdataWithRange:NSMakeRange(i + 1, d.length - i - 1)];
        }
    }
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
    return s.length ? s : @"(日志尾部解码失败或为空)";
}

#pragma mark - 面板构建

// 秒数格式化：>=60 显示「X 分 Y 秒」，否则「X 秒」
static NSString *sf_fmtSecs(NSInteger sec) {
    if (sec < 60) return [NSString stringWithFormat:@"%ld 秒", (long)sec];
    NSInteger m = sec / 60, r = sec % 60;
    return r > 0 ? [NSString stringWithFormat:@"%ld 分 %ld 秒", (long)m, (long)r]
                 : [NSString stringWithFormat:@"%ld 分钟", (long)m];
}

// ===== 配色体系 =====
static UIColor *SFColBG(void)     { return [UIColor colorWithRed:0.11 green:0.11 blue:0.13 alpha:0.98]; }
static UIColor *SFColCard(void)   { return [UIColor colorWithRed:0.17 green:0.17 blue:0.20 alpha:1]; }
static UIColor *SFColAccent(void) { return [UIColor colorWithRed:1.00 green:0.62 blue:0.24 alpha:1]; }
static UIColor *SFColText(void)   { return [UIColor whiteColor]; }
static UIColor *SFColSub(void)    { return [UIColor colorWithRed:0.62 green:0.62 blue:0.68 alpha:1]; }
static UIColor *SFColGreen(void)  { return [UIColor colorWithRed:0.30 green:0.82 blue:0.48 alpha:1]; }
static UIColor *SFColGray(void)   { return [UIColor colorWithRed:0.30 green:0.30 blue:0.35 alpha:1]; }

static UILabel *mkPill(NSString *text, UIColor *bg, UIColor *fg) {
    UILabel *l = [UILabel new];
    l.text = text;
    l.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
    l.textColor = fg;
    l.backgroundColor = bg;
    l.textAlignment = NSTextAlignmentCenter;
    l.layer.cornerRadius = 9;
    l.layer.masksToBounds = YES;
    return l;
}

static UIButton *mkBtn2(NSString *title, UIColor *bg, UIColor *fg, SEL sel, NSInteger tag) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:fg forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    b.backgroundColor = bg;
    b.layer.cornerRadius = 11;
    b.tag = tag;
    [b addTarget:[SFOverlay class] action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

static UIView *sf_buildPanel(UIWindow *w) {
    CGFloat W = MIN(330, w.bounds.size.width - 28);
    CGFloat H = 448;
    UIView *p = [[UIView alloc] initWithFrame:CGRectMake(14, 104, W, H)];
    p.backgroundColor = SFColBG();
    p.layer.cornerRadius = 18;
    p.layer.shadowColor = [UIColor blackColor].CGColor;
    p.layer.shadowOpacity = 0.5;
    p.layer.shadowOffset = CGSizeMake(0, 10);
    p.layer.shadowRadius = 20;

    // 顶部强调条
    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(20, 0, W - 40, 3)];
    bar.backgroundColor = SFColAccent();
    bar.layer.cornerRadius = 1.5;
    [p addSubview:bar];

    CGFloat y = 16;

    // 标题 + 关闭
    UILabel *title = mkLabel(@"SuperFudai", [UIFont boldSystemFontOfSize:17], SFColText());
    title.frame = CGRectMake(18, y, W - 84, 22);
    [p addSubview:title];

    UILabel *sub = mkLabel(@"超级福袋自动参与", [UIFont systemFontOfSize:11], SFColSub());
    sub.frame = CGRectMake(18, y + 23, W - 84, 15);
    [p addSubview:sub];

    UIButton *close = mkBtn2(@"×", SFColCard(), SFColSub(), @selector(onClose), 203);
    close.frame = CGRectMake(W - 50, y - 2, 32, 32);
    close.layer.cornerRadius = 16;
    close.titleLabel.font = [UIFont systemFontOfSize:19 weight:UIFontWeightLight];
    [p addSubview:close];

    y += 50;

    // 状态卡
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(14, y, W - 28, 52)];
    card.backgroundColor = [SFColAccent() colorWithAlphaComponent:0.13];
    card.layer.cornerRadius = 13;
    [p addSubview:card];

    UILabel *dot = mkLabel(@"●", [UIFont systemFontOfSize:10], SFColAccent());
    dot.frame = CGRectMake(12, 0, 16, 52);
    dot.textAlignment = NSTextAlignmentCenter;
    [card addSubview:dot];

    UILabel *state = mkLabel(g_status,
                             [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold],
                             SFColText());
    state.frame = CGRectMake(32, 6, W - 58, 22);
    state.tag = 100;
    [card addSubview:state];

    UILabel *hint = mkLabel(@"进直播间开福袋后自动参与", [UIFont systemFontOfSize:10], SFColSub());
    hint.frame = CGRectMake(32, 28, W - 58, 18);
    [card addSubview:hint];

    y += 52 + 16;

    // 阈值
    UILabel *lth = mkLabel(@"剩余多久参与", [UIFont systemFontOfSize:12 weight:UIFontWeightMedium], SFColSub());
    lth.frame = CGRectMake(18, y, W - 130, 18);
    [p addSubview:lth];

    UILabel *vth = mkPill(sf_fmtSecs(g_thresholdLocal),
                          [SFColAccent() colorWithAlphaComponent:0.20], SFColAccent());
    vth.frame = CGRectMake(W - 112, y - 3, 94, 24);
    vth.tag = 102;
    [p addSubview:vth];
    y += 22;

    UISlider *sth = [[UISlider alloc] initWithFrame:CGRectMake(18, y, W - 36, 32)];
    sth.minimumValue = 10;
    sth.maximumValue = 300;
    sth.value = (float)g_thresholdLocal;
    sth.minimumTrackTintColor = SFColAccent();
    sth.maximumTrackTintColor = SFColCard();
    sth.thumbTintColor = SFColAccent();
    sth.tag = 101;
    [sth addTarget:[SFOverlay class] action:@selector(onThreshold:)
        forControlEvents:UIControlEventValueChanged];
    [p addSubview:sth];
    y += 38;

    // 间隔
    UILabel *lcd = mkLabel(@"两次参与最小间隔", [UIFont systemFontOfSize:12 weight:UIFontWeightMedium], SFColSub());
    lcd.frame = CGRectMake(18, y, W - 130, 18);
    [p addSubview:lcd];

    UILabel *vcd = mkPill(sf_fmtSecs(g_cooldownLocal),
                          [SFColGreen() colorWithAlphaComponent:0.18], SFColGreen());
    vcd.frame = CGRectMake(W - 112, y - 3, 94, 24);
    vcd.tag = 104;
    [p addSubview:vcd];
    y += 22;

    UISlider *scd = [[UISlider alloc] initWithFrame:CGRectMake(18, y, W - 36, 32)];
    scd.minimumValue = 3;
    scd.maximumValue = 180;
    scd.value = (float)g_cooldownLocal;
    scd.minimumTrackTintColor = SFColGreen();
    scd.maximumTrackTintColor = SFColCard();
    scd.thumbTintColor = SFColGreen();
    scd.tag = 103;
    [scd addTarget:[SFOverlay class] action:@selector(onCooldown:)
        forControlEvents:UIControlEventValueChanged];
    [p addSubview:scd];
    y += 40;

    // 按钮行
    CGFloat bw = (W - 36 - 16) / 3;
    UIButton *b1 = mkBtn2(g_enabledLocal ? @"暂停" : @"启动", SFColAccent(),
                          [UIColor colorWithRed:0.12 green:0.10 blue:0.05 alpha:1],
                          @selector(onToggle), 200);
    b1.frame = CGRectMake(18, y, bw, 38);
    [p addSubview:b1];

    UIButton *b2 = mkBtn2(@"解冻", SFColGreen(),
                          [UIColor colorWithRed:0.06 green:0.14 blue:0.09 alpha:1],
                          @selector(onUnfreeze), 201);
    b2.frame = CGRectMake(18 + bw + 8, y, bw, 38);
    [p addSubview:b2];

    UIButton *b3 = mkBtn2(@"导出", SFColGray(), SFColText(),
                          @selector(onExport), 202);
    b3.frame = CGRectMake(18 + 2 * (bw + 8), y, bw, 38);
    [p addSubview:b3];
    y += 50;

    // 日志
    UIView *logBox = [[UIView alloc] initWithFrame:CGRectMake(14, y, W - 28, H - y - 14)];
    logBox.backgroundColor = [UIColor colorWithRed:0.07 green:0.07 blue:0.09 alpha:1];
    logBox.layer.cornerRadius = 12;
    logBox.layer.borderWidth = 1;
    logBox.layer.borderColor = [SFColCard() colorWithAlphaComponent:0.8].CGColor;
    [p addSubview:logBox];

    UITextView *log = [[UITextView alloc] initWithFrame:CGRectMake(8, 6, W - 44, H - y - 26)];
    log.editable = NO;
    log.backgroundColor = [UIColor clearColor];
    log.textColor = [UIColor colorWithRed:0.78 green:0.78 blue:0.82 alpha:1];
    log.font = [UIFont fontWithName:@"Menlo" size:9] ?: [UIFont systemFontOfSize:9];
    log.text = sf_logTail(3000);
    log.tag = 105;
    [logBox addSubview:log];

    return p;
}

#pragma mark - 安装

@implementation SFOverlay

+ (void)install {
    sf_ui(^{
        if (g_badge) return;

        UIWindow *w = SFKeyWindow();
        if (!w) {
            // launch 时 keyWindow 可能还没起来，退避重试
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [self install]; });
            return;
        }

        CGFloat bw = 72, bh = 34;
        g_badge = [[UILabel alloc] initWithFrame:CGRectMake(w.bounds.size.width - bw - 12, 92, bw, bh)];
        g_badge.text = @"福袋 ●";
        g_badge.textAlignment = NSTextAlignmentCenter;
        g_badge.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        g_badge.textColor = [UIColor colorWithRed:1 green:0.62 blue:0.24 alpha:1];
        g_badge.backgroundColor = [UIColor colorWithRed:0.13 green:0.13 blue:0.16 alpha:0.95];
        g_badge.layer.cornerRadius = 17;
        g_badge.layer.masksToBounds = YES;
        g_badge.layer.borderWidth = 1.3;
        g_badge.layer.borderColor = [UIColor colorWithRed:1 green:0.62 blue:0.24 alpha:0.85].CGColor;
        g_badge.layer.shadowColor = [UIColor blackColor].CGColor;
        g_badge.layer.shadowOpacity = 0.35;
        g_badge.layer.shadowOffset = CGSizeMake(0, 4);
        g_badge.layer.shadowRadius = 8;
        g_badge.userInteractionEnabled = YES;
        [w addSubview:g_badge];

        UITapGestureRecognizer *tap =
            [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap)];
        [g_badge addGestureRecognizer:tap];

        UIPanGestureRecognizer *pan =
            [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
        [g_badge addGestureRecognizer:pan];

        [self updateStatus:g_status];
    });
}

+ (void)updateStatus:(NSString *)status {
    if (!status) return;
    sf_ui(^{
        g_status = status;
        if (!g_badge) return;
        // 短版塞进角标，长版塞进面板
        g_badge.text = status.length > 6 ? [status substringToIndex:6] : status;
        if (g_panel) {
            UILabel *s = (UILabel *)[g_panel viewWithTag:100];
            if (s) s.text = status;
        }
    });
}

+ (void)toast:(NSString *)msg {
    if (!msg) return;
    sf_ui(^{
        UIWindow *w = SFKeyWindow();
        if (!w) return;

        CGFloat tw = MIN(320, w.bounds.size.width - 40);
        UILabel *t = [[UILabel alloc] initWithFrame:
                      CGRectMake((w.bounds.size.width - tw) / 2, 140, tw, 56)];
        t.text = msg;
        t.textAlignment = NSTextAlignmentCenter;
        t.numberOfLines = 0;
        t.font = [UIFont boldSystemFontOfSize:14];
        t.textColor = [UIColor whiteColor];
        t.backgroundColor = [UIColor colorWithRed:0.80 green:0.16 blue:0.13 alpha:0.96];
        t.layer.cornerRadius = 16;
        t.layer.masksToBounds = YES;
        t.layer.shadowColor = [UIColor blackColor].CGColor;
        t.layer.shadowOpacity = 0.4;
        t.layer.shadowOffset = CGSizeMake(0, 6);
        t.layer.shadowRadius = 12;
        t.alpha = 0;
        [w addSubview:t];

        [UIView animateWithDuration:0.2 animations:^{ t.alpha = 1; }
                         completion:^(__unused BOOL f) {
            [UIView animateWithDuration:0.3 delay:1.6 options:0 animations:^{
                t.alpha = 0;
            } completion:^(__unused BOOL f2) {
                [t removeFromSuperview];
            }];
        }];
    });
}

#pragma mark - 交互

+ (void)onTap {
    sf_ui(^{
        UIWindow *w = SFKeyWindow();
        if (!w || !g_badge) return;

        if (g_open && g_panel) {
            [g_panel removeFromSuperview];
            g_panel = nil;
            g_open = NO;
            return;
        }

        g_panel = sf_buildPanel(w);
        // 贴在角标下方，越界则贴上方
        CGRect f = g_panel.frame;
        f.origin.x = MAX(8, MIN(w.bounds.size.width - f.size.width - 8, g_badge.frame.origin.x - f.size.width + 64));
        f.origin.y = CGRectGetMaxY(g_badge.frame) + 8;
        if (f.origin.y + f.size.height > w.bounds.size.height - 20) {
            f.origin.y = MAX(20, g_badge.frame.origin.y - f.size.height - 8);
        }
        g_panel.frame = f;
        [w addSubview:g_panel];
        g_open = YES;

        [g_logTimer invalidate];
        g_logTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                      target:self
                                                    selector:@selector(refreshLogOnly)
                                                    userInfo:nil
                                                     repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:g_logTimer forMode:NSRunLoopCommonModes];
        [self refreshLogOnly];
    });
}

+ (void)onPan:(UIPanGestureRecognizer *)g {
    sf_ui(^{
        if (!g_badge) return;
        CGPoint t = [g translationInView:g_badge.superview];
        g_badge.center = CGPointMake(g_badge.center.x + t.x, g_badge.center.y + t.y);
        [g setTranslation:CGPointZero inView:g_badge.superview];

        if (g.state == UIGestureRecognizerStateEnded && g_panel) {
            // 拖动后把面板收起，避免错位
            [g_panel removeFromSuperview];
            g_panel = nil;
            g_open = NO;
        }
    });
}

+ (void)onThreshold:(UISlider *)s {
    g_thresholdLocal = (NSInteger)lroundf(s.value);
    sf_setThreshold(g_thresholdLocal);
    if (g_panel) {
        UILabel *v = (UILabel *)[g_panel viewWithTag:102];
        if (v) v.text = sf_fmtSecs(g_thresholdLocal);
    }
    [self updateStatus:[NSString stringWithFormat:@"阈值 %@", sf_fmtSecs(g_thresholdLocal)]];
}

+ (void)onCooldown:(UISlider *)s {
    g_cooldownLocal = (NSInteger)lroundf(s.value);
    sf_setCooldown(g_cooldownLocal);
    if (g_panel) {
        UILabel *v = (UILabel *)[g_panel viewWithTag:104];
        if (v) v.text = sf_fmtSecs(g_cooldownLocal);
    }
}

+ (void)syncToggleBtn {
    UIButton *b = (UIButton *)[g_panel viewWithTag:200];
    if (!b) return;
    [b setTitle:(g_enabledLocal ? @"暂停" : @"启动") forState:UIControlStateNormal];
    b.backgroundColor = g_enabledLocal ? SFColAccent() : SFColGray();
}

// 外部（换房自动恢复）同步开关状态
+ (void)setEnabledState:(BOOL)on {
    sf_ui(^{
        g_enabledLocal = on;
        [self syncToggleBtn];
        [self updateStatus:(on ? @"运行中" : @"已暂停")];
    });
}

+ (void)onToggle {
    g_enabledLocal = !g_enabledLocal;
    sf_setEnabled(g_enabledLocal);
    [self syncToggleBtn];
    [self updateStatus:(g_enabledLocal ? @"运行中" : @"已暂停")];
}

+ (void)onClose {
    sf_log(@"[UI] 关闭被点击");
    sf_ui(^{
        [g_logTimer invalidate]; g_logTimer = nil;
        [g_panel removeFromSuperview];
        g_panel = nil;
        g_open = NO;
    });
}

+ (void)onUnfreeze {
    sf_unfreeze();
    [self toast:@"已解冻，继续扫描"];
    [self onRefresh];
}

+ (void)refreshLogOnly {
    UITextView *log = (UITextView *)[g_panel viewWithTag:105];
    if (!log) return;
    log.text = sf_logTail(4000);
    if (log.text.length > 1) {
        [log scrollRangeToVisible:NSMakeRange(log.text.length - 1, 1)];
    }
}

+ (void)onRefresh {
    sf_log(@"[UI] 刷新被点击");
    if (!g_panel) return;
    [self refreshLogOnly];
    UILabel *s = (UILabel *)[g_panel viewWithTag:100];
    if (s) {
        NSString *dump = nil;
        @try { dump = sf_dumpState(); } @catch (__unused NSException *e) { }
        s.text = dump.length ? dump : g_status;
    }
}

// 导出：整份日志进剪贴板 + 系统分享面板
+ (void)onExport {
    sf_log(@"[UI] 导出被点击");
    NSString *p = sf_docPath(@"SF.log");
    NSString *full = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
    if (!full.length) {
        [self toast:@"日志为空或不存在"];
        return;
    }
    [UIPasteboard generalPasteboard].string = full;
    sf_log(@"[UI] 已复制 %lu 字符到剪贴板", (unsigned long)full.length);

    NSURL *url = [NSURL fileURLWithPath:p];
    if (!url) { [self toast:@"已复制到剪贴板"]; return; }

    UIActivityViewController *av =
        [[UIActivityViewController alloc] initWithActivityItems:@[url, full]
                                          applicationActivities:nil];
    UIViewController *vc = SFKeyWindow().rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (av.popoverPresentationController) {
        av.popoverPresentationController.sourceView = g_panel ?: SFKeyWindow();
        av.popoverPresentationController.sourceRect =
            CGRectMake(CGRectGetMidX((g_panel ?: SFKeyWindow()).bounds), 40, 1, 1);
    }
    [vc presentViewController:av animated:YES completion:nil];
}

@end
