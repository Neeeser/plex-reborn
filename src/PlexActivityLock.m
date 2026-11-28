// Lock the fields of Plex's activities (PMKActivity) that two threads share.
//
// Plex updates an activity, such as a download's progress, on its activity
// manager's background queue, and replaces the activity's contextInfo,
// responseInfo, title and subtitle there. The download badge on a movie or
// episode (PMKMetadataDownloadProgressController) reads contextInfo on the main
// thread at the same time. The properties are nonatomic, so the main thread
// could load the old dictionary just as the background queue released it and
// then crash using the freed object (EXC_BAD_ACCESS under
// -[PMKMetadataDownloadProgressController activityDidEndWithNotification:]).
// It happened when a download ended or restarted, and more often the more
// often activities refresh.
//
// The getters and setters of those fields now take a shared lock, and a getter
// returns its own reference, so a value read on one thread stays alive while
// another thread replaces it.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <os/lock.h>

static os_unfair_lock PLXActivityFieldsLock = OS_UNFAIR_LOCK_INIT;

static id PLXLockedGet(id self, Ivar ivar) {
    os_unfair_lock_lock(&PLXActivityFieldsLock);
    id value = object_getIvar(self, ivar); // the strong local retains it inside the lock
    os_unfair_lock_unlock(&PLXActivityFieldsLock);
    return value;
}

static void PLXLockedSet(id self, Ivar ivar, id value) {
    os_unfair_lock_lock(&PLXActivityFieldsLock);
    id old = object_getIvar(self, ivar); // released after the unlock, so no dealloc runs inside the lock
    object_setIvarWithStrongDefault(self, ivar, value);
    os_unfair_lock_unlock(&PLXActivityFieldsLock);
    (void)old;
}

static void PLXLockField(Class cls, NSString *name) {
    Ivar ivar = class_getInstanceVariable(cls, [@"_" stringByAppendingString:name].UTF8String);
    NSString *setterName = [NSString stringWithFormat:@"set%@%@:", [name substringToIndex:1].uppercaseString, [name substringFromIndex:1]];
    Method getter = class_getInstanceMethod(cls, NSSelectorFromString(name));
    Method setter = class_getInstanceMethod(cls, NSSelectorFromString(setterName));
    if (!ivar || !getter || !setter) {
        NSLog(@"PlexReborn: PMKActivity.%@ not found; left unlocked", name);
        return;
    }
    method_setImplementation(getter, imp_implementationWithBlock(^id(id self) { return PLXLockedGet(self, ivar); }));
    method_setImplementation(setter, imp_implementationWithBlock(^(id self, id value) { PLXLockedSet(self, ivar, value); }));
}

__attribute__((constructor)) static void PLXInstallActivityLock(void) {
    Class activity = NSClassFromString(@"PMKActivity");
    if (!activity) return;
    for (NSString *name in @[@"contextInfo", @"responseInfo", @"title", @"subtitle"]) PLXLockField(activity, name);
}
