#import <AppKit/AppKit.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <unistd.h>

// Each child belongs to one XCTest pipe. Closing its writer also cleans up
// uncooperative and protected fixtures without sending any teardown signals.
static void *watchParent(void *unused) {
    char byte;
    ssize_t count;
    do { count = read(STDIN_FILENO, &byte, 1); } while (count > 0 || (count < 0 && errno == EINTR));
    _exit(0);
}

@interface FixtureDelegate : NSObject <NSApplicationDelegate>
@property (copy) NSString *marker;
@property BOOL refusesQuit;
@end
@implementation FixtureDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    [@"ready" writeToFile:self.marker atomically:YES encoding:NSUTF8StringEncoding error:nil];
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    [@"quit" writeToFile:[self.marker stringByAppendingString:@".quit"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return self.refusesQuit ? NSTerminateCancel : NSTerminateNow;
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) return 2;
        NSString *mode = @(argv[1]), *marker = @(argv[2]);
        if (![marker hasPrefix:@"/private/tmp/sweep-test-"]) return 2;
        pthread_t parent;
        if (pthread_create(&parent, NULL, watchParent, NULL) != 0) return 3;
        alarm(45);
        signal(SIGTERM, [mode isEqualToString:@"term"] ? SIG_DFL : SIG_IGN);
        sigset_t signals;
        sigemptyset(&signals);
        sigaddset(&signals, SIGTERM);
        pthread_sigmask(SIG_UNBLOCK, &signals, NULL);
        if ([mode hasPrefix:@"gui"]) {
            NSApplication *app = NSApplication.sharedApplication;
            [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
            FixtureDelegate *delegate = [FixtureDelegate new];
            delegate.marker = marker;
            delegate.refusesQuit = [mode isEqualToString:@"gui-stubborn"];
            app.delegate = delegate;
            [app run];
        } else {
            [@"ready" writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:nil];
            for (;;) pause();
        }
    }
    return 0;
}
