#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#import <util.h>
#include "ssh_terminal_darwin.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static NSString *const VHTerminalURL = @"vhttpd-terminal://local/index.html";
static const NSUInteger VHInputLimit = 256 * 1024;

@interface VHTerminalWindow : NSObject <NSWindowDelegate, WKURLSchemeHandler, WKNavigationDelegate, WKScriptMessageHandler> {
@public
    NSString *controlPath;
    pid_t sshPid;
    BOOL ended;
}
@property(nonatomic, retain) NSWindow *window;
@property(nonatomic, retain) WKWebView *web;
@property(nonatomic, retain) NSURL *assets;
@property(nonatomic, copy) NSArray<NSString *> *arguments;
@property(nonatomic, retain) NSTimer *ioTimer;
@property(nonatomic, retain) NSMutableData *pendingInput;
@property(nonatomic, retain) id clipboardMonitor;
@property(nonatomic) int master;
@property(nonatomic) BOOL sendingOutput;
@property(nonatomic) BOOL english;
@end

static NSMutableDictionary<NSString *, VHTerminalWindow *> *vhTerminals;

static void vh_reap_terminal(pid_t pid) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (int attempt = 0; attempt < 50; ++attempt) {
            pid_t result = waitpid(pid, NULL, WNOHANG);
            if (result == pid || (result < 0 && errno != EINTR)) return;
            usleep(10000);
        }
        kill(pid, SIGKILL);
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
    });
}

@implementation VHTerminalWindow

- (void)dealloc {
    [controlPath release];
    [_window release];
    [_web release];
    [_assets release];
    [_arguments release];
    [_pendingInput release];
    [_clipboardMonitor release];
    [super dealloc];
}

- (void)stopSSH {
    ended = YES;
    [self.ioTimer invalidate];
    self.ioTimer = nil;
    if (self.master >= 0) {
        close(self.master);
        self.master = -1;
    }
    if (sshPid > 0) {
        kill(sshPid, SIGTERM);
        vh_reap_terminal(sshPid);
        sshPid = 0;
    }
    [self.pendingInput setLength:0];
}

- (void)windowWillClose:(NSNotification *)notification {
    [self retain];
    [self stopSSH];
    [NSEvent removeMonitor:self.clipboardMonitor];
    self.clipboardMonitor = nil;
    [self.web.configuration.userContentController removeScriptMessageHandlerForName:@"terminal"];
    self.web.navigationDelegate = nil;
    self.window.delegate = nil;
    self.window.contentView = nil;
    self.web = nil;
    if (vhTerminals[controlPath] == self) [vhTerminals removeObjectForKey:controlPath];
    [self autorelease];
}

- (void)copySelection {
    [self.web evaluateJavaScript:@"window.terminalSelection?.() || ''" completionHandler:^(id text, NSError *error) {
        if (![text isKindOfClass:NSString.class] || ![text length] || [text length] > VHInputLimit) return;
        NSPasteboard *board = NSPasteboard.generalPasteboard;
        [board clearContents];
        [board setString:text forType:NSPasteboardTypeString];
    }];
}

- (void)pasteClipboard {
    if (self.master < 0) return;
    NSString *text = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
    if (text.length && [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= VHInputLimit) {
        [self.web callAsyncJavaScript:@"window.terminalPaste(text)" arguments:@{@"text": text}
            inFrame:nil inContentWorld:WKContentWorld.pageWorld completionHandler:nil];
    }
}

- (void)monitorClipboardShortcuts {
    self.clipboardMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
        NSEventModifierFlags flags = event.modifierFlags & (NSEventModifierFlagCommand |
            NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagShift);
        if (event.window != self.window || flags != NSEventModifierFlagCommand) return event;
        NSString *key = event.charactersIgnoringModifiers.lowercaseString;
        if ([key isEqualToString:@"c"]) {
            [self copySelection];
            return nil;
        }
        if ([key isEqualToString:@"v"]) {
            [self pasteClipboard];
            return nil;
        }
        return event;
    }];
}

- (void)webView:(WKWebView *)webView startURLSchemeTask:(id<WKURLSchemeTask>)task {
    NSString *url = task.request.URL.absoluteString;
    NSString *file = nil;
    NSString *mime = @"application/javascript";
    if ([url isEqualToString:VHTerminalURL]) {
        file = @"index.html";
        mime = @"text/html";
    } else if ([url isEqualToString:@"vhttpd-terminal://local/ghostty-web.js"]) {
        file = @"ghostty-web.js";
    } else if ([url isEqualToString:@"vhttpd-terminal://local/terminal.js"]) {
        file = @"terminal.js";
    }
    NSData *data = file ? [NSData dataWithContentsOfURL:[self.assets URLByAppendingPathComponent:file]] : nil;
    if (!data) {
        [task didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorFileDoesNotExist userInfo:nil]];
        return;
    }
    NSURLResponse *response = [[[NSURLResponse alloc] initWithURL:task.request.URL MIMEType:mime
        expectedContentLength:data.length textEncodingName:@"utf-8"] autorelease];
    [task didReceiveResponse:response];
    [task didReceiveData:data];
    [task didFinish];
}

- (void)webView:(WKWebView *)webView stopURLSchemeTask:(id<WKURLSchemeTask>)task {}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action
    decisionHandler:(void (^)(WKNavigationActionPolicy))decision {
    BOOL permitted = !ended && action.targetFrame.isMainFrame &&
        action.navigationType == WKNavigationTypeOther &&
        [action.request.URL.absoluteString isEqualToString:VHTerminalURL];
    decision(permitted ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    [self stopSSH];
    self.window.title = self.english ? @"SSH Terminal · Web content stopped" : @"SSH 终端 · 页面已退出";
}

- (void)writeOutput:(NSData *)data completion:(void (^)(id, NSError *))completion {
    NSString *script = [NSString stringWithFormat:@"window.terminalOutput('%@')",
        [data base64EncodedStringWithOptions:0]];
    [self.web evaluateJavaScript:script completionHandler:completion];
}

- (void)endWithMessage:(NSString *)message {
    [self stopSSH];
    NSString *line = [NSString stringWithFormat:@"\r\n[%@]\r\n", message];
    [self writeOutput:[line dataUsingEncoding:NSUTF8StringEncoding] completion:nil];
}

- (void)servicePTY:(NSTimer *)timer {
    if (self.pendingInput.length) {
        ssize_t count = write(self.master, self.pendingInput.bytes, self.pendingInput.length);
        if (count > 0) {
            [self.pendingInput replaceBytesInRange:NSMakeRange(0, (NSUInteger)count) withBytes:NULL length:0];
        }
    }
    if (self.sendingOutput) return;
    unsigned char bytes[16384];
    ssize_t count = read(self.master, bytes, sizeof(bytes));
    if (count > 0) {
        self.sendingOutput = YES;
        [self writeOutput:[NSData dataWithBytes:bytes length:(NSUInteger)count] completion:^(id result, NSError *error) {
            self.sendingOutput = NO;
            if (error && !ended) [self stopSSH];
        }];
        return;
    }
    if (count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
        [self endWithMessage:self.english ? @"SSH terminal session ended." : @"SSH 终端会话已结束。"];
    }
}

- (struct winsize)windowSize:(NSDictionary *)payload {
    NSNumber *columns = payload[@"cols"];
    NSNumber *rows = payload[@"rows"];
    if (![columns isKindOfClass:NSNumber.class] || ![rows isKindOfClass:NSNumber.class]) {
        return (struct winsize){0};
    }
    NSInteger width = columns.integerValue, height = rows.integerValue;
    if (width < 2 || width > 1000 || height < 2 || height > 1000) return (struct winsize){0};
    return (struct winsize){.ws_row = (unsigned short)height, .ws_col = (unsigned short)width};
}

- (void)startSSH:(struct winsize)size {
    struct stat info;
    if (lstat(controlPath.fileSystemRepresentation, &info) != 0 ||
        !S_ISSOCK(info.st_mode) || info.st_uid != geteuid()) {
        [self endWithMessage:self.english ? @"Reconnect to the server first." : @"请先重新连接服务器。"];
        return;
    }

    // Prepare every argument before forking. The child runs only execv/_exit.
    char *argv[32] = {0};
    for (NSUInteger index = 0; index < self.arguments.count; ++index) {
        argv[index] = (char *)[self.arguments[index] UTF8String];
    }
    int master = -1;
    sshPid = forkpty(&master, NULL, NULL, &size);
    if (sshPid == 0) {
        execv("/usr/bin/env", argv);
        _exit(127);
    }
    self.master = master;
    if (sshPid < 0 || fcntl(master, F_SETFD, FD_CLOEXEC) < 0 || fcntl(master, F_SETFL, O_NONBLOCK) < 0) {
        [self endWithMessage:self.english ? @"Could not open the SSH terminal." : @"无法打开 SSH 终端。"];
        return;
    }

    self.ioTimer = [NSTimer timerWithTimeInterval:0.015 target:self selector:@selector(servicePTY:)
        userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.ioTimer forMode:NSRunLoopCommonModes];
}

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    if (!message.frameInfo.isMainFrame ||
        ![message.frameInfo.request.URL.absoluteString isEqualToString:VHTerminalURL] ||
        ![message.body isKindOfClass:NSDictionary.class]) return;
    NSDictionary *body = message.body;
    NSString *type = body[@"type"];
    if (![type isKindOfClass:NSString.class]) return;

    if ([type isEqualToString:@"loadFailed"]) {
        [self stopSSH];
        self.window.title = self.english ? @"SSH Terminal · Failed to load" : @"SSH 终端 · 加载失败";
    } else if ([type isEqualToString:@"ready"] && !ended && self.master < 0) {
        struct winsize size = [self windowSize:body];
        if (size.ws_col > 0) [self startSSH:size];
    } else if ([type isEqualToString:@"resize"] && self.master >= 0) {
        struct winsize size = [self windowSize:body];
        if (size.ws_col > 0) ioctl(self.master, TIOCSWINSZ, &size);
    } else if ([type isEqualToString:@"input"] && self.master >= 0) {
        NSString *input = body[@"data"];
        if (![input isKindOfClass:NSString.class]) return;
        NSData *bytes = [input dataUsingEncoding:NSUTF8StringEncoding];
        if (bytes.length > VHInputLimit - self.pendingInput.length) {
            NSBeep();
            return;
        }
        [self.pendingInput appendData:bytes];
    }
}
@end

int vhttpd_ssh_terminal_open(const char *control, const char *host,
                            const char *user, int port, const char *title, int english) {
    NSString *path = [NSString stringWithUTF8String:control];
    if (!path.length) return 0;
    VHTerminalWindow *previous = vhTerminals[path];
    if (previous && !previous->ended) {
        [previous.window makeKeyAndOrderFront:nil];
        [previous.web evaluateJavaScript:@"window.focusTerminal?.()" completionHandler:nil];
        return 1;
    }
    [previous.window close];

    NSURL *assets = [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"ssh-terminal" isDirectory:YES];
    for (NSString *file in @[@"index.html", @"terminal.js", @"ghostty-web.js"]) {
        if (![NSFileManager.defaultManager isReadableFileAtPath:[assets URLByAppendingPathComponent:file].path]) {
            return 0;
        }
    }

    if (!vhTerminals) vhTerminals = [[NSMutableDictionary alloc] init];
    VHTerminalWindow *session = [[[VHTerminalWindow alloc] init] autorelease];
    vhTerminals[path] = session;
    session.master = -1;
    session->controlPath = [path copy];
    session.english = english != 0;
    session.assets = assets;
    session.pendingInput = [NSMutableData data];

    // This client may open a channel on the authenticated socket only.
    // A stale/missing socket cannot cause another connection or a password prompt.
    NSMutableArray *args = [NSMutableArray arrayWithArray:@[
        @"/usr/bin/env", @"TERM=xterm-256color", @"/usr/bin/ssh", @"-F", @"/dev/null",
        @"-tt", @"-e", @"none", @"-S", path, @"-o", @"ControlMaster=no",
        @"-o", @"BatchMode=yes", @"-o", @"ProxyCommand=/usr/bin/false"
    ]];
    if (port > 0) [args addObjectsFromArray:@[@"-p", [NSString stringWithFormat:@"%d", port]]];
    if (*user) [args addObjectsFromArray:@[@"-l", [NSString stringWithUTF8String:user]]];
    [args addObjectsFromArray:@[@"--", [NSString stringWithUTF8String:host]]];
    session.arguments = args;

    WKWebViewConfiguration *config = [[[WKWebViewConfiguration alloc] init] autorelease];
    config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    [config setURLSchemeHandler:session forURLScheme:@"vhttpd-terminal"];
    [config.userContentController addScriptMessageHandler:session name:@"terminal"];
    session.web = [[[WKWebView alloc] initWithFrame:NSZeroRect configuration:config] autorelease];
    session.web.navigationDelegate = session;
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
        NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable;
    session.window = [[[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 830, 520)
        styleMask:style backing:NSBackingStoreBuffered defer:NO] autorelease];
    session.window.releasedWhenClosed = NO;
    session.window.delegate = session;
    session.window.title = [NSString stringWithUTF8String:title];
    session.window.contentMinSize = NSMakeSize(360, 230);
    session.window.contentView = session.web;
    [session monitorClipboardShortcuts];
    [session.window center];
    [session.window makeKeyAndOrderFront:nil];
    [session.window makeFirstResponder:session.web];
    [session.web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:VHTerminalURL]]];
    return 1;
}

void vhttpd_ssh_terminal_disconnect(const char *control) {
    NSString *path = [NSString stringWithUTF8String:control];
    if (path.length) [vhTerminals[path].window close];
}

void vhttpd_ssh_terminal_close(void) {
    for (VHTerminalWindow *terminal in vhTerminals.allValues) [terminal.window close];
    [vhTerminals release];
    vhTerminals = nil;
}
