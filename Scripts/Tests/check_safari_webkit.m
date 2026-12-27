// Load the extension in an ephemeral WebKit controller. No Safari profile or native location is used.
#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>

@interface LocationFixture : NSObject <WKWebExtensionControllerDelegate, WKNavigationDelegate, WKWebExtensionTab>
@property (strong) WKWebExtensionController *controller;
@property (strong) WKWebExtensionContext *context;
@property (strong) WKWebView *view;
@property (strong) WKWebExtensionMessagePort *port;
@property BOOL grant;
@property NSUInteger acknowledgements;
@end

@implementation LocationFixture
- (WKWebView *)webViewForWebExtensionContext:(WKWebExtensionContext *)context { return self.view; }

- (void)publishSecondPoint:(BOOL)second {
    double now = [NSDate date].timeIntervalSince1970 * 1000;
    NSDictionary *payload = @{
        @"state": @"ready", @"accuracy": @10, @"sentAt": @(now), @"validUntil": @(now + 11000),
        @"latitude": second ? @35.7 : @37.5, @"longitude": second ? @139.7 : @127,
        @"languageTag": second ? @"ja-JP" : @"ko-KR", @"timeZoneID": second ? @"Asia/Tokyo" : @"Asia/Seoul",
        @"revision": second ? @"second" : @"first"
    };
    NSString *key = @"hopworld.safari.location.v1";
    [self.port sendMessage:@{@"name": key, @"userInfo": @{key: payload}} completionHandler:^(NSError *error) {
        if (error) { NSLog(@"Native port failed %@", error); exit(2); }
    }];
}

- (void)webExtensionController:(WKWebExtensionController *)controller sendMessage:(id)message
   toApplicationWithIdentifier:(NSString *)app forExtensionContext:(WKWebExtensionContext *)context
                  replyHandler:(void (^)(id, NSError *))reply {
    reply(@{@"state": @"direct"}, nil);
    // First acknowledgement is for getCurrentPosition, second for the watch's initial point.
    if ([message[@"type"] isEqual:@"applied"] && ++self.acknowledgements == 2) {
        [self publishSecondPoint:YES];
    }
}

- (void)webExtensionController:(WKWebExtensionController *)controller connectUsingMessagePort:(WKWebExtensionMessagePort *)port
           forExtensionContext:(WKWebExtensionContext *)context completionHandler:(void (^)(NSError *))done {
    self.port = port;
    done(nil);
    // Simulate a cold background page waiting for the host's next heartbeat.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (self.grant ? 3000 : 50) * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [self publishSecondPoint:NO];
    });
}

- (void)webView:(WKWebView *)view didFinishNavigation:(WKNavigation *)navigation {
    NSString *script = @"const geo = navigator.geolocation;"
        "if (!geo || !geo.getCurrentPosition.toString().includes('requestFix') ||"
        " !geo.watchPosition.toString().includes('requestFix')) return 'missing extension hooks';"
        "const point = p => [p.coords.latitude,p.coords.longitude,p.coords.accuracy,navigator.language,"
        " Intl.DateTimeFormat().resolvedOptions().timeZone].join('|');"
        "let first = await new Promise(ok => geo.getCurrentPosition(p => ok(point(p)), e => ok('error '+e.code)));"
        "if(first.startsWith('error')) return first;"
        "return await new Promise(ok => { const points = [first];"
        " const id = geo.watchPosition(p => { points.push(point(p));"
        " if(points.length === 3){geo.clearWatch(id); ok(points.join(','));} }, e => ok('watch error '+e.code)); });";
    [view callAsyncJavaScript:script arguments:nil inFrame:nil inContentWorld:WKContentWorld.pageWorld
            completionHandler:^(id result, NSError *error) {
        NSString *expected = self.grant ? @"37.5|127|10|ko-KR|Asia/Seoul,37.5|127|10|ko-KR|Asia/Seoul,35.7|139.7|10|ja-JP|Asia/Tokyo" : @"error 1";
        NSLog(@"WebKit position result %@", error ?: result);
        // A denied request must not fetch a location lease from the host.
        BOOL portMatches = self.grant ? self.port != nil : self.port == nil;
        exit([result isEqual:expected] && portMatches && !self.context.errors.count ? 0 : 3);
    }];
}

- (void)start:(NSURL *)resources {
    NSURL *url = [NSURL URLWithString:@"http://127.0.0.1/"];
    self.controller = [[WKWebExtensionController alloc] initWithConfiguration:WKWebExtensionControllerConfiguration.nonPersistentConfiguration];
    self.controller.delegate = self;
    [WKWebExtension extensionWithResourceBaseURL:resources completionHandler:^(WKWebExtension *extension, NSError *err) {
        if (!extension || extension.errors.count) { NSLog(@"Manifest error %@", err ?: extension.errors); exit(2); }
        self.context = [[WKWebExtensionContext alloc] initForExtension:extension];
        self.context.hasAccessToPrivateData = YES;
        [self.context setPermissionStatus:WKWebExtensionContextPermissionStatusGrantedExplicitly forPermission:WKWebExtensionPermissionNativeMessaging];
        [self.context setPermissionStatus:WKWebExtensionContextPermissionStatusGrantedExplicitly forURL:url];
        NSError *error = nil;
        if (![self.controller loadExtensionContext:self.context error:&error]) { NSLog(@"Load error %@", error); exit(2); }
        WKWebViewConfiguration *config = [WKWebViewConfiguration new];
        config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
        config.webExtensionController = self.controller;
        self.view = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 600, 400) configuration:config];
        self.view.navigationDelegate = self;
        [self.controller didOpenTab:self];
        [self.view loadHTMLString:@"<!doctype html><title>Local location fixture</title>" baseURL:url];
    }];
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        LocationFixture *fixture = [LocationFixture new];
        fixture.grant = argc > 2;
        [fixture start:[NSURL fileURLWithPath:@(argv[1]) isDirectory:YES]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            NSLog(@"WebKit timeout %@", fixture.context.errors);
            exit(4);
        });
        [NSApp run];
        return 1;
    }
}
