// Stop Plex crashing when a video fails to start over a bad connection.
//
// When the play queue request fails and the video is started again, Plex can
// end up with a play queue that never loaded: it has no content source and no
// server. If the next request (the playback decision) also fails, Plex's error
// handling makes that empty play queue tell the server which item is current.
// Building that request with no server inserts nil into an array and the app
// aborts. Seen over Plex's relay on cellular, where both requests failed with
// TLS errors seconds apart.
//
// A play queue with no server has nothing to tell, so the current item is set
// without notifying the server and Plex shows its usual playback error.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>

static IMP PLXOrigSetCurrentObject;

static BOOL PLXPlayQueueHasServer(id strategy) {
    SEL sourceGetter = NSSelectorFromString(@"contentSource");
    if (![strategy respondsToSelector:sourceGetter]) return YES;
    id source = ((id (*)(id, SEL))objc_msgSend)(strategy, sourceGetter);
    SEL serverGetter = NSSelectorFromString(@"server");
    if (![source respondsToSelector:serverGetter]) return source != nil;
    return ((id (*)(id, SEL))objc_msgSend)(source, serverGetter) != nil;
}

static id PLXSetCurrentObject(id self, SEL _cmd, id object, BOOL notifyingServer, id handler) {
#if TARGET_OS_SIMULATOR
    // Regression test switch: with PLX_TEST_NO_START_GUARD=1 Plex behaves as before.
    BOOL guardOn = !getenv("PLX_TEST_NO_START_GUARD");
#else
    BOOL guardOn = YES;
#endif
    if (guardOn && notifyingServer && !PLXPlayQueueHasServer(self)) {
        NSLog(@"PlexReborn: play queue has no server, setting the current item without telling the server");
        notifyingServer = NO;
    }
    return ((id (*)(id, SEL, id, BOOL, id))PLXOrigSetCurrentObject)(self, _cmd, object, notifyingServer, handler);
}

#if TARGET_OS_SIMULATOR
// Simulator test hook: with PLX_TEST_FAIL_START=1 in the launch environment,
// the first play queue request and the first playback decision are sent to a
// closed port, the way both failed over the relay.
static IMP PLXOrigTask, PLXOrigTaskWithHandler;
static NSURLRequest *PLXFailStartRequest(NSURLRequest *request) {
    static BOOL failedQueue, failedDecision;
    if (!getenv("PLX_TEST_FAIL_START")) return request;
    NSString *path = request.URL.path;
    BOOL queue = [path isEqualToString:@"/playQueues"] && [request.HTTPMethod isEqualToString:@"POST"];
    BOOL decision = [path isEqualToString:@"/video/:/transcode/universal/decision"];
    if (queue && !failedQueue) failedQueue = YES;
    else if (decision && failedQueue && !failedDecision) failedDecision = YES;
    else return request;
    NSLog(@"PlexReborn: test: failing %@", path);
    NSMutableURLRequest *broken = [request mutableCopy];
    NSURLComponents *components = [NSURLComponents componentsWithURL:request.URL resolvingAgainstBaseURL:NO];
    components.host = @"127.0.0.1";
    components.port = @1;
    broken.URL = components.URL;
    return broken;
}
// Regression test: `notifyutil -p plexreborn.starttest` asks a play queue that
// never loaded (no content source, no server) to tell the server about a new
// current item, the call that crashed on the phone. Without the guard
// (PLX_TEST_NO_START_GUARD=1) the app aborts; with it the log says "survived".
static void PLXRunStartTest(void) {
    id strategy = [[NSClassFromString(@"PMKPlayQueueServerStrategy") alloc] init];
    id item = [[NSClassFromString(@"PMKPlayQueueMetadata") alloc] init];
    [item setValue:@"1" forKey:@"playQueueItemID"];
    SEL set = NSSelectorFromString(@"setCurrentObject:notifyingServer:withCompletionHandler:");
    ((id (*)(id, SEL, id, BOOL, id))objc_msgSend)(strategy, set, item, YES, ^(id result, NSError *error) {});
    NSLog(@"PlexReborn: start test: survived");
}
static id PLXTask(NSURLSession *self, SEL _cmd, NSURLRequest *request) {
    return ((id (*)(id, SEL, id))PLXOrigTask)(self, _cmd, PLXFailStartRequest(request));
}
static id PLXTaskWithHandler(NSURLSession *self, SEL _cmd, NSURLRequest *request, id handler) {
    return ((id (*)(id, SEL, id, id))PLXOrigTaskWithHandler)(self, _cmd, PLXFailStartRequest(request), handler);
}
#endif

__attribute__((constructor)) static void PLXInstallFailedStartGuard(void) {
    Class strategy = NSClassFromString(@"PMKPlayQueueServerStrategy");
    Method set = strategy ? class_getInstanceMethod(strategy, NSSelectorFromString(@"setCurrentObject:notifyingServer:withCompletionHandler:")) : NULL;
    if (set) PLXOrigSetCurrentObject = method_setImplementation(set, (IMP)PLXSetCurrentObject);
#if TARGET_OS_SIMULATOR
    PLXOrigTask = method_setImplementation(class_getInstanceMethod(NSURLSession.class, @selector(dataTaskWithRequest:)), (IMP)PLXTask);
    PLXOrigTaskWithHandler = method_setImplementation(class_getInstanceMethod(NSURLSession.class, @selector(dataTaskWithRequest:completionHandler:)), (IMP)PLXTaskWithHandler);
    int token;
    notify_register_dispatch("plexreborn.starttest", &token, dispatch_get_main_queue(), ^(int t) { PLXRunStartTest(); });
#endif
}
