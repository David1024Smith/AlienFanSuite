#import <AppKit/AppKit.h>
#import "AppDelegate.h"

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        /* 单实例防重：避免登录项与 LaunchAgent 同时拉起两个 FanControl 互相抢风扇 */
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"com.dongdong.FanControl";
        pid_t myPid = getpid();
        BOOL background = NO;
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--background") == 0) background = YES;
        }
        NSArray<NSRunningApplication *> *others =
            [NSRunningApplication runningApplicationsWithBundleIdentifier:bid];
        for (NSRunningApplication *inst in others) {
            if (inst.processIdentifier != myPid) {
                if (!background) {
                    [[NSDistributedNotificationCenter defaultCenter]
                        postNotificationName:@"com.dongdong.FanControl.ShowWindow"
                                      object:nil
                                    userInfo:nil
                          deliverImmediately:YES];
                }
                return 0;
            }
        }

        NSApplication *app = [NSApplication sharedApplication];
        /* 默认以菜单栏后台模式启动，不占 Dock 图标；打开主窗口时再按需切换 */
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        AppDelegate *delegate = [AppDelegate new];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
