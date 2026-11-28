// Keep downloads running while the app is in the background.
//
// Plex downloads inside the app, through its embedded server (NanoPMS). When
// the app leaves the screen it asks iOS for a short background task, which
// expires after about 30 seconds, and iOS then suspends the app with the
// downloads half done. When the app runs again, every request the engine had
// open has outlived its timeout at once, the engine's check of the server
// connection fails, it finds no server for its downloads, and it cancels them
// and deletes the partial files. Over Plex's relay an episode takes long enough
// that this happened to most downloads: one ran from 11:55 to 12:23, was
// cancelled the moment the app came back, and started again from zero.
//
// While a download activity is running and the app is on screen, this submits
// a continued processing task (iOS 26), which lets the app keep running in the
// background and shows progress in a system Live Activity: the episode being
// downloaded as the title, its progress as the bar, and how many others are
// downloading or done as the subtitle. The task ends when the downloads finish,
// and stops if the person cancels it there or iOS expires it, in which case the
// app is suspended as before.
#import <UIKit/UIKit.h>
#import <BackgroundTasks/BackgroundTasks.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/log.h>

// NSLog hides its arguments in the device log; these messages carry no personal data.
static void PLXLog(NSString *message) { os_log(OS_LOG_DEFAULT, "PlexReborn: %{public}@", message); }

// How long to keep the task after the last download activity ends: the engine
// takes a few seconds between one episode finishing and the next starting.
static const NSTimeInterval PLXIdleGrace = 20;
// How often to ask Plex's activity managers for fresh progress while in the background.
static const NSTimeInterval PLXPollInterval = 3;
static const int64_t PLXProgressUnits = 10000;

static IMP PLXOrigCommonInit, PLXOrigDidStart, PLXOrigDidUpdate, PLXOrigDidEnd;
static NSHashTable *PLXManagers;             // PMKActivityManager, weak
// UUID -> what this module last read from a running download activity. It keeps
// copies instead of the activity, whose fields Plex changes on another thread.
static NSMutableDictionary<NSString *, NSDictionary *> *PLXLive;
static NSMutableArray<NSString *> *PLXOrder;  // UUIDs of PLXLive in the order they started
static NSUInteger PLXDoneCount;                // downloads finished during this task
static NSString *PLXShownTitle, *PLXShownSubtitle;
static NSString *PLXTaskPrefix;
static BOOL PLXSubmitted, PLXHeld; // PLXHeld: stopped by the person or iOS, or not permitted, until the next visit
static BGTask *PLXTask API_AVAILABLE(ios(26.0));
static NSTimer *PLXTimer;
static NSDate *PLXIdleSince;

static id PLXGet(id object, NSString *getter) {
    SEL sel = NSSelectorFromString(getter);
    return [object respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(object, sel) : nil;
}

static BOOL PLXGetBool(id object, NSString *getter) {
    SEL sel = NSSelectorFromString(getter);
    return [object respondsToSelector:sel] && ((BOOL (*)(id, SEL))objc_msgSend)(object, sel);
}

// Plex also counts its subscription refreshes ("Refreshing Sub") as download
// activities; only the ones that transfer a file name a grabber.
static BOOL PLXIsDownload(id activity) {
    if (!PLXGetBool(activity, @"isDownloadActivity") && !PLXGetBool(activity, @"isProcessingDownloadActivity")) return NO;
    id context = PLXGet(activity, @"contextInfo");
    return [context isKindOfClass:NSDictionary.class] && context[@"grabber"];
}

static NSString *PLXKey(id activity) {
    id uuid = PLXGet(activity, @"UUID");
    return uuid ? [uuid description] : [NSString stringWithFormat:@"%p", activity];
}

// Plex keeps an activity's progress as a percentage.
static double PLXFraction(id activity) {
    id progress = PLXGet(activity, @"progress");
    double value = 0;
    if ([progress respondsToSelector:@selector(fractionCompleted)]) value = [progress fractionCompleted];
    else if ([progress respondsToSelector:@selector(doubleValue)]) value = [progress doubleValue] / 100.0;
    return MIN(MAX(value, 0), 1);
}

static void PLXFinishTask(BOOL success) API_AVAILABLE(ios(26.0)) {
    [PLXTimer invalidate];
    PLXTimer = nil;
    if (PLXTask) {
        PLXLog(success ? @"background downloads task ends (done)" : @"background downloads task ends (stopped)");
        [PLXTask setTaskCompletedWithSuccess:success];
    }
    PLXTask = nil;
    PLXSubmitted = NO;
    PLXDoneCount = 0;
    PLXShownTitle = PLXShownSubtitle = nil;
}

static void PLXReport(void) API_AVAILABLE(ios(26.0)) {
    BGContinuedProcessingTask *task = (BGContinuedProcessingTask *)PLXTask;
    if (!task) return;
    // The bar follows the download that started first, so it does not jump
    // between two episodes that download at the same time.
    NSDictionary *shown = PLXOrder.count ? PLXLive[PLXOrder.firstObject] : nil;
    double fraction = [shown[@"fraction"] doubleValue];
    task.progress.totalUnitCount = PLXProgressUnits;
    task.progress.completedUnitCount = shown ? (int64_t)(fraction * PLXProgressUnits) : PLXProgressUnits;

    NSString *title = shown ? shown[@"name"] : @"Plex downloads";
    if (PLXOrder.count > 1) title = [NSString stringWithFormat:@"%@ +%lu more", title, (unsigned long)PLXOrder.count - 1];
    NSMutableArray *parts = [NSMutableArray array];
    [parts addObject:shown ? [NSString stringWithFormat:@"%d%% of this episode", (int)(fraction * 100)] : @"Finishing"];
    if (PLXDoneCount) [parts addObject:[NSString stringWithFormat:@"%lu done", (unsigned long)PLXDoneCount]];
    NSString *subtitle = [parts componentsJoinedByString:@" \u00b7 "];
    // Sending the same text again re-presents the Live Activity, which made it
    // come back after the person swiped it away.
    if ([title isEqualToString:PLXShownTitle] && [subtitle isEqualToString:PLXShownSubtitle]) return;
    PLXShownTitle = title;
    PLXShownSubtitle = subtitle;
    [task updateTitle:title subtitle:subtitle];
}

static void PLXTick(void) API_AVAILABLE(ios(26.0)) {
    // Plex polls its activities only while the app is on screen.
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
        for (id manager in PLXManagers.allObjects) {
            if ([manager respondsToSelector:NSSelectorFromString(@"update")]) ((void (*)(id, SEL))objc_msgSend)(manager, NSSelectorFromString(@"update"));
        }
    }
    PLXReport();
    if (PLXLive.count) {
        PLXIdleSince = nil;
    } else if (!PLXIdleSince) {
        PLXIdleSince = [NSDate date];
    } else if (-PLXIdleSince.timeIntervalSinceNow > PLXIdleGrace) {
        PLXFinishTask(YES);
    }
}

static void PLXRunTask(BGTask *task) API_AVAILABLE(ios(26.0)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        PLXLog([NSString stringWithFormat:@"background downloads task runs (%lu downloads)", (unsigned long)PLXLive.count]);
        if (PLXTask) {
            // A task is already running; one Live Activity is enough.
            [task setTaskCompletedWithSuccess:YES];
            return;
        }
        PLXTask = task;
        PLXIdleSince = nil;
        task.expirationHandler = ^{
            dispatch_async(dispatch_get_main_queue(), ^{
                // The person cancelled it in the Live Activity, or iOS needed the resources.
                PLXLog(@"background downloads task expired");
                PLXHeld = YES;
                PLXFinishTask(NO);
            });
        };
        [PLXTimer invalidate];
        PLXTimer = [NSTimer scheduledTimerWithTimeInterval:PLXPollInterval repeats:YES block:^(NSTimer *timer) { PLXTick(); }];
        PLXTick();
    });
}

static void PLXSubmitIfNeeded(void) {
    if (@available(iOS 26.0, *)) {
        if (PLXSubmitted || PLXHeld || !PLXLive.count) return;
        // A continued processing task can only start on behalf of the app on screen.
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
            PLXLog(@"background downloads task waits for the app to come on screen");
            return;
        }
        PLXLog([NSString stringWithFormat:@"background downloads task requested for %lu downloads", (unsigned long)PLXLive.count]);
        BGTaskScheduler *scheduler = BGTaskScheduler.sharedScheduler;
        // Info.plist lists "<prefix>*"; each task registers its own full identifier,
        // since iOS rejects registering the wildcard itself.
        NSString *identifier = [PLXTaskPrefix stringByAppendingString:NSUUID.UUID.UUIDString];
        if (![scheduler registerForTaskWithIdentifier:identifier usingQueue:nil launchHandler:^(BGTask *task) { PLXRunTask(task); }]) {
            PLXLog([NSString stringWithFormat:@"background downloads unavailable; %@* is not in BGTaskSchedulerPermittedIdentifiers", PLXTaskPrefix]);
            PLXHeld = YES;
            return;
        }
        BGContinuedProcessingTaskRequest *request = [[BGContinuedProcessingTaskRequest alloc] initWithIdentifier:identifier
                                                                                                           title:@"Plex downloads"
                                                                                                        subtitle:@"Starting"];
        request.strategy = BGContinuedProcessingTaskRequestSubmissionStrategyFail;
        NSError *error;
        if ([scheduler submitTaskRequest:request error:&error]) {
            PLXSubmitted = YES;
            PLXLog(@"background downloads task submitted");
        } else {
            PLXLog([NSString stringWithFormat:@"background downloads task refused: %@", error]);
            PLXHeld = YES; // try again on the next visit, not on every progress update
        }
    }
}

static void PLXActivityChanged(id activity, BOOL ended) {
    if (!PLXIsDownload(activity)) return;
    // Read the activity here, on the thread Plex updates it on.
    NSString *key = PLXKey(activity);
    BOOL over = ended || PLXGetBool(activity, @"hasEnded");
    BOOL failed = PLXGetBool(activity, @"isCancelled") || PLXGetBool(activity, @"hasError");
    // Plex titles every download activity "Downloading" and puts the episode in the subtitle.
    id name = PLXGet(activity, @"subtitle");
    if (![name isKindOfClass:NSString.class] || ![name length]) name = @"Plex download";
    NSDictionary *snapshot = @{@"fraction": @(PLXFraction(activity)), @"name": name};
    dispatch_async(dispatch_get_main_queue(), ^{
        if (over) {
            if (PLXLive[key]) {
                [PLXLive removeObjectForKey:key];
                [PLXOrder removeObject:key];
                if (!failed) PLXDoneCount++;
            }
        } else {
            if (!PLXLive[key]) {
                [PLXOrder addObject:key];
                PLXLog([NSString stringWithFormat:@"download activity: title %@, subtitle %@, context keys %@",
                        PLXGet(activity, @"title"), PLXGet(activity, @"subtitle"), [PLXGet(activity, @"contextInfo") allKeys]]);
            }
            PLXLive[key] = snapshot;
        }
        PLXSubmitIfNeeded();
    });
}

static void PLXDidStart(id self, SEL _cmd) {
    ((void (*)(id, SEL))PLXOrigDidStart)(self, _cmd);
    PLXActivityChanged(self, NO);
}

static void PLXDidUpdate(id self, SEL _cmd) {
    ((void (*)(id, SEL))PLXOrigDidUpdate)(self, _cmd);
    PLXActivityChanged(self, NO);
}

static void PLXDidEnd(id self, SEL _cmd) {
    ((void (*)(id, SEL))PLXOrigDidEnd)(self, _cmd);
    PLXActivityChanged(self, YES);
}

// iOS only lets an app register task identifiers that its Info.plist lists
// under BGTaskSchedulerPermittedIdentifiers, prefixed with its bundle ID. A
// release IPA gets its bundle ID only when the person signs it, so the entry is
// added here, from the bundle ID the app is running under.
static IMP PLXOrigInfoDictionary, PLXOrigObjectForInfoKey;
static NSString *const PLXPermittedKey = @"BGTaskSchedulerPermittedIdentifiers";

static NSArray *PLXPermittedIdentifiers(NSArray *listed) {
    NSString *ours = [PLXTaskPrefix stringByAppendingString:@"*"];
    if (![listed isKindOfClass:NSArray.class]) return @[ours];
    return [listed containsObject:ours] ? listed : [listed arrayByAddingObject:ours];
}

static NSDictionary *PLXInfoDictionary(NSBundle *self, SEL _cmd) {
    NSDictionary *info = ((id (*)(id, SEL))PLXOrigInfoDictionary)(self, _cmd);
    if (self != NSBundle.mainBundle || !info) return info;
    static NSDictionary *patched;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *copy = [info mutableCopy];
        copy[PLXPermittedKey] = PLXPermittedIdentifiers(info[PLXPermittedKey]);
        patched = [copy copy];
    });
    return patched;
}

static id PLXObjectForInfoKey(NSBundle *self, SEL _cmd, NSString *key) {
    id value = ((id (*)(id, SEL, id))PLXOrigObjectForInfoKey)(self, _cmd, key);
    if (self != NSBundle.mainBundle || ![key isEqualToString:PLXPermittedKey]) return value;
    return PLXPermittedIdentifiers(value);
}

static void PLXCommonInit(id self, SEL _cmd) {
    ((void (*)(id, SEL))PLXOrigCommonInit)(self, _cmd);
    dispatch_async(dispatch_get_main_queue(), ^{ [PLXManagers addObject:self]; });
}

__attribute__((constructor)) static void PLXInstallBackgroundDownloads(void) {
    if (@available(iOS 26.0, *)) {} else return;
    Class activity = NSClassFromString(@"PMKActivity");
    Class manager = NSClassFromString(@"PMKActivityManager");
    Method start = class_getInstanceMethod(activity, NSSelectorFromString(@"didStart"));
    Method update = class_getInstanceMethod(activity, NSSelectorFromString(@"didUpdateInformation"));
    Method end = class_getInstanceMethod(activity, NSSelectorFromString(@"didEnd"));
    Method init = class_getInstanceMethod(manager, NSSelectorFromString(@"commonInit"));
    if (!start || !update || !end || !init) return;
    PLXManagers = [NSHashTable weakObjectsHashTable];
    PLXLive = [NSMutableDictionary dictionary];
    PLXOrder = [NSMutableArray array];
    PLXTaskPrefix = [NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".downloads."];
    PLXOrigInfoDictionary = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(infoDictionary)), (IMP)PLXInfoDictionary);
    PLXOrigObjectForInfoKey = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(objectForInfoDictionaryKey:)), (IMP)PLXObjectForInfoKey);
    PLXOrigDidStart = method_setImplementation(start, (IMP)PLXDidStart);
    PLXOrigDidUpdate = method_setImplementation(update, (IMP)PLXDidUpdate);
    PLXOrigDidEnd = method_setImplementation(end, (IMP)PLXDidEnd);
    PLXOrigCommonInit = method_setImplementation(init, (IMP)PLXCommonInit);
    // A new visit to the app may submit again after the person stopped the task.
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        PLXHeld = NO;
        PLXSubmitIfNeeded();
    }];
}
