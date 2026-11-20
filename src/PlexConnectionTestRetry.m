// Retry a failed connection test for the relay and for the connection in use.
//
// Plex tests a server connection by requesting "/" on it. It gives the test up
// to 5 attempts only for connections that say they reconnect on errors; server
// connections, including the relay, get a single attempt. Over Plex's relay on
// cellular about a third of short requests fail with a TLS error while video
// keeps streaming, so one failed test was enough for Plex to drop the relay it
// was playing over, spend 15 seconds testing every other address, restart the
// video and then stop with "Server connection was lost".
//
// The relay and the connection currently in use get a few attempts instead.
// Other addresses keep Plex's single attempt, so startup on a network where
// they are unreachable takes no longer than before.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

static const NSUInteger PLXConnectionTestAttempts = 3;
static const void *PLXRetriesGivenKey = &PLXRetriesGivenKey;
static IMP PLXOrigPerformTest;

static id PLXGet(id object, NSString *getter) {
    SEL sel = NSSelectorFromString(getter);
    return [object respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(object, sel) : nil;
}

static BOOL PLXWorthRetrying(id connection) {
    if (!connection) return NO;
    // Plex prints a connection's route in its description ("plex,published,relayed,verified").
    if ([[connection description] containsString:@",relayed,"]) return YES;
    return PLXGet(PLXGet(connection, @"connectionManager"), @"activeConnection") == connection;
}

static void PLXPerformTest(id self, SEL _cmd, NSUInteger remainingAttempts) {
    // Plex calls this again for each retry; only the first call decides how many there are.
    if (!objc_getAssociatedObject(self, PLXRetriesGivenKey)) {
        objc_setAssociatedObject(self, PLXRetriesGivenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#if TARGET_OS_SIMULATOR
        BOOL retryOn = !getenv("PLX_TEST_NO_TEST_RETRY");
#else
        BOOL retryOn = YES;
#endif
        if (retryOn && remainingAttempts < PLXConnectionTestAttempts - 1 && PLXWorthRetrying(PLXGet(self, @"connection"))) {
            NSLog(@"PlexReborn: testing %@ with %lu retries", PLXGet(self, @"connection"), (unsigned long)(PLXConnectionTestAttempts - 1));
            remainingAttempts = PLXConnectionTestAttempts - 1;
        }
    }
    ((void (*)(id, SEL, NSUInteger))PLXOrigPerformTest)(self, _cmd, remainingAttempts);
}

#if TARGET_OS_SIMULATOR
// Simulator test hook: with PLX_TEST_FAIL_RELAY_TEST=1 in the launch
// environment, the first test of a relay connection (a request for "/" on port
// 8443) is sent to a closed port, the way a relay test failed on the phone.
static IMP PLXOrigTask, PLXOrigTaskWithHandler;
static NSURLRequest *PLXFailFirstRelayTest(NSURLRequest *request) {
    static BOOL failed;
    if (failed || !getenv("PLX_TEST_FAIL_RELAY_TEST")) return request;
    if (![request.URL.path isEqualToString:@"/"] || request.URL.port.integerValue != 8443) return request;
    failed = YES;
    NSLog(@"PlexReborn: test: failing the relay connection test");
    NSMutableURLRequest *broken = [request mutableCopy];
    NSURLComponents *components = [NSURLComponents componentsWithURL:request.URL resolvingAgainstBaseURL:NO];
    components.host = @"127.0.0.1";
    components.port = @1;
    broken.URL = components.URL;
    return broken;
}
static id PLXTask(NSURLSession *self, SEL _cmd, NSURLRequest *request) {
    return ((id (*)(id, SEL, id))PLXOrigTask)(self, _cmd, PLXFailFirstRelayTest(request));
}
static id PLXTaskWithHandler(NSURLSession *self, SEL _cmd, NSURLRequest *request, id handler) {
    return ((id (*)(id, SEL, id, id))PLXOrigTaskWithHandler)(self, _cmd, PLXFailFirstRelayTest(request), handler);
}
#endif

__attribute__((constructor)) static void PLXInstallConnectionTestRetry(void) {
    Class operation = NSClassFromString(@"PMKConnectionTestOperation");
    Method perform = operation ? class_getInstanceMethod(operation, NSSelectorFromString(@"performConnectionTestWithRemainingAttempts:")) : NULL;
    if (perform) PLXOrigPerformTest = method_setImplementation(perform, (IMP)PLXPerformTest);
#if TARGET_OS_SIMULATOR
    PLXOrigTask = method_setImplementation(class_getInstanceMethod(NSURLSession.class, @selector(dataTaskWithRequest:)), (IMP)PLXTask);
    PLXOrigTaskWithHandler = method_setImplementation(class_getInstanceMethod(NSURLSession.class, @selector(dataTaskWithRequest:completionHandler:)), (IMP)PLXTaskWithHandler);
#endif
}
