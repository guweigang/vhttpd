// Compile with: clang -I. -framework AppKit -framework CoreText \
//   desktop/ci/verify_macos_window_constraints.m -o /tmp/workbench-window-test
#import "desktop/workbench_window.h"

@interface VHTTPDWindowProbe : NSObject <NSWindowDelegate>
@property(nonatomic, assign) BOOL resized;
@property(nonatomic, assign) BOOL closed;
@end
@implementation VHTTPDWindowProbe
- (void)windowDidResize:(NSNotification *)notification { self.resized = YES; }
- (void)windowWillClose:(NSNotification *)notification { self.closed = YES; }
@end

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSWindow *owned = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 980, 740)
            styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable)
            backing:NSBackingStoreBuffered defer:NO];
        // Deliberately do not order the window front. This reproduces background
        // startup where looking up NSApp.keyWindow/mainWindow silently fails.
        NSCAssert(NSApp.keyWindow == nil && NSApp.mainWindow == nil, @"test window unexpectedly activated");
        vhttpd_workbench_window_minimum((void *)owned, 760, 660);
        NSCAssert(NSEqualSizes(owned.contentMinSize, NSMakeSize(760, 660)), @"owned window minimum was not installed");
        NSSize expected = [owned frameRectForContentRect:NSMakeRect(0, 0, 760, 660)].size;
        NSCAssert(NSEqualSizes(owned.minSize, expected), @"frame minimum does not include title bar");
        NSCAssert(owned.tabbingMode == NSWindowTabbingModeDisallowed, @"unexpected native window tabbing");
        NSTextView *editor = [[NSTextView alloc] initWithFrame:NSMakeRect(12, 12, 200, 40)];
        [owned.contentView addSubview:editor];
        NSCAssert([owned makeFirstResponder:editor], @"test editor did not receive focus");
        // Programmatic frames bypass AppKit's interactive min-size checks.
        [owned setContentSize:NSMakeSize(100, 120)];
        vhttpd_workbench_window_content_floor((void *)owned, 760, 660);
        NSCAssert(NSEqualSizes(owned.contentView.bounds.size, NSMakeSize(760, 660)), @"undersized content was not restored");
        NSCAssert(owned.firstResponder == editor, @"size correction changed keyboard focus");
        [owned setContentSize:NSMakeSize(1200, 800)];
        vhttpd_workbench_window_content_floor((void *)owned, 760, 660);
        NSCAssert(NSEqualSizes(owned.contentView.bounds.size, NSMakeSize(1200, 800)), @"valid user size was changed");
        vhttpd_workbench_window_minimum(NULL, 760, 660);
        // A close-to-tray request must preserve the exact window and editor.
        owned.releasedWhenClosed = NO;
        VHTTPDWindowProbe *probe = [VHTTPDWindowProbe new];
        owned.delegate = probe;
        vhttpd_workbench_close_to_tray((void *)owned,1);
        [(id)owned.delegate windowDidResize:[NSNotification notificationWithName:NSWindowDidResizeNotification object:owned]];
        NSCAssert(probe.resized, @"ui resize callback was not forwarded");
        [owned performClose:nil];
        [owned close];
        NSCAssert(![NSApp.delegate applicationShouldTerminateAfterLastWindowClosed:NSApp], @"closing the window terminated the app");
        NSCAssert(owned.contentView != nil, @"closed window lost its content");
        NSCAssert(!owned.visible, @"closed window remained visible");
        NSCAssert(owned.delegate == probe, @"ui window delegate was replaced");
        vhttpd_workbench_close_to_tray((void *)owned,0);
        [owned close];
        NSCAssert([NSApp.delegate applicationShouldTerminateAfterLastWindowClosed:NSApp], @"explicit quit was intercepted");
        NSApp.delegate = nil;
        owned.delegate = nil;
        [probe release];
        [editor release];
        [owned release];

        // Verify vhttpd_workbench_configure_app_menu removes duplicate upstream
        // Window menus/items while preserving localized window commands and About/Quit.
        {
            NSMenu *bar = [[NSMenu alloc] init];
            NSMenuItem *appItem = [[NSMenuItem alloc] init];
            NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"vhttpd workbench"];
            [appMenu addItem:[[[NSMenuItem alloc] initWithTitle:@"Hide vhttpd workbench" action:@selector(hide:) keyEquivalent:@"h"] autorelease]];
            [appMenu addItem:[NSMenuItem separatorItem]];
            [appMenu addItem:[[[NSMenuItem alloc] initWithTitle:@"Quit vhttpd workbench" action:@selector(terminate:) keyEquivalent:@"q"] autorelease]];
            appItem.submenu = appMenu;
            [bar addItem:appItem];

            NSMenuItem *zhWinItem = [[NSMenuItem alloc] initWithTitle:@"窗口" action:nil keyEquivalent:@""];
            NSMenu *zhWinMenu = [[NSMenu alloc] initWithTitle:@"窗口"];
            NSMenuItem *minRow = [[[NSMenuItem alloc] initWithTitle:@"最小化" action:@selector(handleMenuItem:) keyEquivalent:@"m"] autorelease];
            minRow.target = bar;
            [zhWinMenu addItem:minRow];
            zhWinItem.submenu = zhWinMenu;
            [bar addItem:zhWinItem];

            NSMenuItem *helpItem = [[NSMenuItem alloc] initWithTitle:@"帮助" action:nil keyEquivalent:@""];
            NSMenu *helpMenu = [[NSMenu alloc] initWithTitle:@"帮助"];
            NSMenuItem *aboutRow = [[[NSMenuItem alloc] initWithTitle:@"关于 vhttpd workbench" action:@selector(handleMenuItem:) keyEquivalent:@""] autorelease];
            aboutRow.target = bar;
            [helpMenu addItem:aboutRow];
            helpItem.submenu = helpMenu;
            [bar addItem:helpItem];

            // Upstream ui appends an English Window menu under Chinese UI.
            NSMenuItem *extraWinItem = [[NSMenuItem alloc] initWithTitle:@"Window" action:nil keyEquivalent:@""];
            NSMenu *extraWinMenu = [[NSMenu alloc] initWithTitle:@"Window"];
            [extraWinMenu addItem:[[[NSMenuItem alloc] initWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"] autorelease]];
            [extraWinMenu addItem:[[[NSMenuItem alloc] initWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""] autorelease]];
            [extraWinMenu addItem:[NSMenuItem separatorItem]];
            [extraWinMenu addItem:[[[NSMenuItem alloc] initWithTitle:@"Bring All to Front" action:@selector(arrangeInFront:) keyEquivalent:@""] autorelease]];
            extraWinItem.submenu = extraWinMenu;
            [bar addItem:extraWinItem];

            [NSApp setMainMenu:bar];
            [NSApp setWindowsMenu:extraWinMenu];
            vhttpd_workbench_configure_app_menu("关于 vhttpd workbench", "退出工作台");
            NSCAssert(bar.numberOfItems == 3, @"duplicate upstream Window menu was not removed");
            NSCAssert([[bar itemAtIndex:1].title isEqualToString:@"窗口"], @"localized Window menu disappeared");
            NSCAssert([bar itemAtIndex:1].submenu.numberOfItems == 1, @"localized Window menu item count changed");
            NSCAssert([[appMenu itemAtIndex:0].title isEqualToString:@"关于 vhttpd workbench"], @"About item was not moved to Application menu");
            NSCAssert([appMenu itemWithTitle:@"退出工作台"] != nil, @"Quit item was not localized");

            // English UI: upstream appends responder-chain items to the declared Window menu.
            [zhWinMenu addItem:[NSMenuItem separatorItem]];
            [zhWinMenu addItem:[[[NSMenuItem alloc] initWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"] autorelease]];
            [zhWinMenu addItem:[[[NSMenuItem alloc] initWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""] autorelease]];
            [zhWinMenu addItem:[NSMenuItem separatorItem]];
            [zhWinMenu addItem:[[[NSMenuItem alloc] initWithTitle:@"Bring All to Front" action:@selector(arrangeInFront:) keyEquivalent:@""] autorelease]];
            vhttpd_workbench_configure_app_menu("关于 vhttpd workbench", "退出工作台");
            NSCAssert(zhWinMenu.numberOfItems == 1, @"duplicate responder-chain window items were not stripped");

            [NSApp setMainMenu:nil];
            [extraWinMenu release]; [extraWinItem release];
            [helpMenu release]; [helpItem release];
            [zhWinMenu release]; [zhWinItem release];
            [appMenu release]; [appItem release];
            [bar release];
        }
        puts("PASS owned NSWindow constraints, close-to-tray preservation, delegate preservation, menu normalization and explicit quit");
    }
    return 0;
}
