// ============================================================================
//  SuperFudai.m
//  抖音直播间「超级福袋」自动参与 dylib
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
#import "SFOverlay.h"

#pragma mark - 类型别名

typedef id __attribute__((ns_returns_retained)) (*SF_MsgSend0)(id, SEL);
typedef void (*SF_ImpV0)(id, SEL);
typedef void (*SF_ImpV1O)(id, SEL, id);
typedef void (*SF_ImpV2O)(id, SEL, id, id);
typedef void (*SF_ImpV1LL)(id, SEL, long long);
typedef void (*SF_ImpV1I)(id, SEL, int);

#pragma mark - 配置

static NSInteger g_threshold   = 5;
static NSInteger g_cooldown    = 3;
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
                for (NSString *sn in @[@"joinLottery", @"applyLottery", @"participate",
                                       @"join", @"apply", @"onJoinClick", @"grabLottery"]) {
                    SEL s = NSSelectorFromString(sn);
                    if ([obj respondsToSelector:s]) { g_joinSel = s; break; }
                }
                if (g_joinSel) break;
            }
        }
    });

    if (changed) {
        sf_log(@"模型 lottery=%@ room=%@ anchor=%@",
               g_lotteryId ?: @"-", g_roomId ?: @"-", g_anchorId ?: @"-");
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
    if (cur <= (long long)g_threshold && cur > 0) {
        sf_log(@"倒计时 %lld 秒（阈值 %ld）", cur, (long)g_threshold);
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

        id target = g_model;
        Class cls = g_joinClass;
        SEL sel = g_joinSel;

        if (!target || !cls || !sel) {
            for (NSString *cn in g_joinClassNames) {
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
                for (NSString *sn in @[@"joinLottery", @"applyLottery", @"participate",
                                       @"join", @"apply", @"onJoinClick", @"grabLottery"]) {
                    SEL s = NSSelectorFromString(sn);
                    if (inst && [inst respondsToSelector:s]) {
                        target = inst; cls = c; sel = s;
                        break;
                    }
                }
                if (target && sel) break;
            }
        }

        if (!target || !sel) {
            sf_log(@"未找到参与入口，跳过本次（模型=%@）",
                   target ? NSStringFromClass([target class]) : @"nil");
            return;
        }

        g_rounds += 1;
        g_joined = YES;
        g_lastJoinAt = [NSDate date];

        sf_log(@"第 %ld 轮参与 → %@ %@", (long)g_rounds,
               NSStringFromClass(cls), NSStringFromSelector(sel));

        @try {
            ((SF_ImpV0)objc_msgSend)(target, sel);
            sf_log(@"参与调用已发出");[SFOverlay updateStatus:@"参与中·等开奖"];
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
};

typedef struct {
    const char *needle;
    SFKind      kind;
} SFNeedle;

static const SFNeedle kNeedles[] = {
    { "setlottery",       SFKindModel     },
    { "updatelottery",    SFKindModel     },
    { "bindlottery",      SFKindModel     },
    { "setluckybag",      SFKindModel     },
    { "setfudai",         SFKindModel     },
    { "setbenefit",       SFKindModel     },
    { "setjackpot",       SFKindModel     },
    { "setactivity",      SFKindModel     },

    { "setremaintime",    SFKindCountdown },
    { "setlefttime",      SFKindCountdown },
    { "setleftseconds",   SFKindCountdown },
    { "setcountdown",     SFKindCountdown },
    { "setsurplus",       SFKindCountdown },
    { "settimedown",      SFKindCountdown },
    { "setdrawtime",      SFKindCountdown },
    { "setendtime",       SFKindCountdown },

    { "setiswin",         SFKindResult    },
    { "setwin",           SFKindResult    },
    { "setresult",        SFKindResult    },
    { "setawardlist",     SFKindResult    },
    { "setprizelist",     SFKindResult    },
    { "onlotteryresult",  SFKindResult    },
    { "handlelotteryresult", SFKindResult },
    { "lotterydidfinish", SFKindResult    },
    { "onlotteryend",     SFKindResult    },
    { "onwinresult",      SFKindResult    },

    { "joinlottery",      SFKindJoin      },
    { "applylottery",     SFKindJoin      },
    { "participat",       SFKindJoin      },
    { "onjoinclick",      SFKindJoin      },
    { "joinclick",        SFKindJoin      },
    { "grablottery",      SFKindJoin      },
    { "ongrab",           SFKindJoin      },
    { "joinactivity",     SFKindJoin      },
    { "receiveaward",     SFKindJoin      },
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

static void sf_dispatch(SFKind kind, id self, id obj, long long num) {
    if (!self) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        switch (kind) {
            case SFKindModel:     sf_absorbModel(obj ?: self); break;
            case SFKindCountdown: sf_absorbCountdown(num, obj); break;
            case SFKindResult:    sf_absorbResult(obj, num); break;
            case SFKindJoin:      break;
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

            if (kind == SFKindJoin) {
                NSString *cn = [NSString stringWithUTF8String:cname];
                if (![g_joinClassNames containsObject:cn]) {
                    [g_joinClassNames addObject:cn];
                }
            }

            sf_hookOne(c, ms[j], kind);
        }
        if (ms) free(ms);
    }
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

    if (remain < 0 || remain > 86400) return;

    // 剩余时间自行衰减，不依赖 App 再推
    sf_onMainSync( ^{ g_remaining = remain; });

    if (remain > 0 && remain <= (long long)g_threshold) {
        __block BOOL already = NO;
        sf_onMainSync( ^{ already = g_joined; });
        if (!already) {
            sf_log(@"触发参与（剩余 %lld 秒 <= 阈值 %ld）", remain, (long)g_threshold);[SFOverlay updateStatus:[NSString stringWithFormat:@"倒计时 %lld 秒", remain]];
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
    sf_log(@"就绪。进直播间开一个超级福袋，看 SF.log");[SFOverlay install];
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
