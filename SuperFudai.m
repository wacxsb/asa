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

@interface SFOverlay : NSObject
+ (void)install;                          // 挂到 keyWindow，装不上会自动重试
+ (void)updateStatus:(NSString *)status;  // 更新浮标文字
+ (void)toast:(NSString *)msg;            // 顶部闪一下，2 秒消失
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
    sf_onMainSync( ^{
        if (lid.length && ![lid isEqualToString:g_lotteryId ?: @""]) {
            g_lotteryId = lid; changed = YES;
        }
        if (rid.length && ![rid isEqualToString:g_roomId ?: @""]) {
            g_roomId = rid; changed = YES;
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

        // 真实参与入口：onLotteryButtonClick（零参按钮 handler，AwemeCore 实测）
        id target = g_model;
        BOOL ok = (target && [target respondsToSelector:@selector(onLotteryButtonClick)]);

        if (!ok) {
            for (NSString *cn in @[@"AWELiveCommercialLotteryComponent",
                                   @"AWELiveCommercialLotteryFloatingView",
                                   @"IESLiveLotteryStore",
                                   @"IESLiveLotteryFloatingView",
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
            sf_log(@"未找到 onLotteryButtonClick，跳过（target=%@）",
                   target ? NSStringFromClass([target class]) : @"nil");
            return;
        }

        // 第一步：开面板。真实流程必须先点浮层，否则按钮 handler 内部状态不齐
        id opener = target;
        if (![opener respondsToSelector:@selector(lotteryFloatingViewClicked)]) {
            Class fc = NSClassFromString(@"AWELiveCommercialLotteryFloatingView");
            if (fc) {
                for (NSString *sm in @[@"sharedInstance", @"shared", @"sharedManager"]) {
                    SEL s = NSSelectorFromString(sm);
                    if ([fc respondsToSelector:s]) {
                        id f = ((SF_MsgSend0)objc_msgSend)((id)fc, s);
                        if (f && [f respondsToSelector:@selector(lotteryFloatingViewClicked)]) {
                            opener = f; break;
                        }
                    }
                }
            }
        }

        void (^doJoin)(void) = ^{
            if (g_frozen) return;
            g_rounds += 1;
            g_joined = YES;
            g_lastJoinAt = [NSDate date];
            sf_log(@"第 %ld 轮参与 → %@ onLotteryButtonClick",
                   (long)g_rounds, NSStringFromClass([target class]));
            @try {
                ((SF_ImpV0)objc_msgSend)(target, @selector(onLotteryButtonClick));
                sf_log(@"参调用已发出");
                [SFOverlay updateStatus:@"参与中·等开奖"];
            } @catch (__unused NSException *e) {
                sf_log(@"参与调用异常 %@", e.reason ?: @"");
                g_joined = NO;
            }
        };

        if (opener && [opener respondsToSelector:@selector(lotteryFloatingViewClicked)]) {
            @try {
                ((SF_ImpV0)objc_msgSend)(opener, @selector(lotteryFloatingViewClicked));
                sf_log(@"① 开面板 → %@", NSStringFromClass([opener class]));
            } @catch (__unused NSException *e) {
                sf_log(@"开面板异常 %@", e.reason ?: @"");
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), doJoin);
            return;
        }

        doJoin();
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

#pragma mark - 调度器

static void sf_onTick(void) {
    if (!g_enabled) return;
    if (sf_is_frozen()) return;

    __block long long remain = -1;
    sf_onMainSync( ^{
        if (g_remaining >= 0) {
            remain = g_remaining;
        } else if (g_drawTime > 0) {
            remain = g_drawTime - (long long)[[NSDate date] timeIntervalSince1970];
        }
    });

    // 主动问 getCurrentLotteryRemainTime（真实 getter）
    // g_model 只有 setter 触发才有；setter 不走这条路时用单例兜底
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

        static NSString *lastProbeClass = nil;
        for (id probe in probes) {
            if (![probe respondsToSelector:rs]) continue;
            NSString *cn = NSStringFromClass([probe class]);
            if (![cn isEqualToString:lastProbeClass ?: @""]) {
                lastProbeClass = cn;
                sf_log(@"[PROBE] 命中 lottery 对象 class=%@", cn);
            }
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

    static long long lastTickShown = -999;
    if (remain < 0) {
        if (lastTickShown != -998) { lastTickShown = -998;
            sf_log(@"[TICK] 无剩余秒 (model=%@ probe=%@)",
                   g_model ? NSStringFromClass([g_model class]) : @"nil",
                   (g_model && [g_model respondsToSelector:NSSelectorFromString(@"getCurrentLotteryRemainTime")]) ? @"yes" : @"no"); }
        return;
    }
    if (remain > 86400) return;
    if (remain != lastTickShown) {
        lastTickShown = remain;
        sf_log(@"[TICK] remain=%lld", remain);
    }
    sf_onMainSync( ^{ g_remaining = remain; });

    if (remain > 0 && remain <= (long long)g_threshold) {
        __block BOOL already = NO;
        sf_onMainSync( ^{ already = g_joined; });
        if (!already) {
            sf_log(@"触发参与（剩余 %lld 秒 <= 阈值 %ld）", remain, (long)g_threshold);
            [SFOverlay updateStatus:[NSString stringWithFormat:@"倒计时 %lld 秒", remain]];
            sf_fireJoin();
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
static BOOL       g_open = NO;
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

    UIButton *b3 = mkBtn2(@"刷新", SFColGray(), SFColText(),
                          @selector(onRefresh), 202);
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

+ (void)onToggle {
    g_enabledLocal = !g_enabledLocal;
    sf_setEnabled(g_enabledLocal);
    UIButton *b = (UIButton *)[g_panel viewWithTag:200];
    if (b) {
        [b setTitle:(g_enabledLocal ? @"暂停" : @"启动") forState:UIControlStateNormal];
        b.backgroundColor = g_enabledLocal ? SFColAccent() : SFColGray();
    }
    [self updateStatus:(g_enabledLocal ? @"运行中" : @"已暂停")];
}

+ (void)onClose {
    sf_log(@"[UI] 关闭被点击");
    sf_ui(^{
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

+ (void)onRefresh {
    sf_log(@"[UI] 刷新被点击");
    if (!g_panel) return;
    UITextView *log = (UITextView *)[g_panel viewWithTag:105];
    if (log) {
        log.text = sf_logTail(3000);
        [log scrollRangeToVisible:NSMakeRange(log.text.length > 1 ? log.text.length - 1 : 0, 1)];
    }
    UILabel *s = (UILabel *)[g_panel viewWithTag:100];
    if (s) {
        NSString *dump = nil;
        @try { dump = sf_dumpState(); } @catch (__unused NSException *e) { }
        s.text = dump.length ? dump : g_status;
    }
}

@end
