// Backdrop — shows your Google Calendar as a live Mac desktop wallpaper.
//
// How it works:
//   • One borderless window per screen, placed on the *desktop* layer (the
//     same layer as the wallpaper), so it sits behind icons and all apps.
//   • Each window shows index.html (bundled in the app) in a WKWebView
//     (Safari's engine, built into macOS).
//   • Every 60 s the app downloads your calendar's secret .ics link(s) and,
//     if anything changed, hands the text to the page to redraw.
//   • A menu-bar icon holds the "months shown" slider and settings.
//
// Written in Objective-C (not Swift) because Objective-C builds with the
// tools that ship on this Mac without any extra installs.

#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#import <ServiceManagement/ServiceManagement.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <Carbon/Carbon.h>   // only for the system-wide ⌃⌥H shortcut

static const NSTimeInterval kRefreshSeconds = 60;
static NSString *const kThemes[] = { @"auto", @"midnight", @"sunset", @"ocean", @"forest", @"graphite", @"paper", @"blush" };
static NSString *const kThemeNames[] = { @"Auto (follows light/dark)", @"Midnight", @"Sunset", @"Ocean", @"Forest", @"Graphite", @"Paper", @"Blush" };
static const int kThemeCount = 8;

#pragma mark - Settings

static NSUserDefaults *Defaults(void) { return NSUserDefaults.standardUserDefaults; }

// The secret calendar link(s) live in the macOS Keychain — the Mac's encrypted
// password store — not in a plain settings file and never in the project folder.
static NSString *const kKCService = @"local.backdrop.calendar";
static NSDictionary *KCQuery(void) {
  return @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: kKCService,
            (__bridge id)kSecAttrAccount: @"calendarURLs" };
}
static NSArray *KCLoad(void) {
  NSMutableDictionary *q = [KCQuery() mutableCopy];
  q[(__bridge id)kSecReturnData] = @YES;
  q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
  CFTypeRef out = NULL;
  if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess) return nil;
  NSData *d = (__bridge_transfer NSData *)out;
  id a = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
  return [a isKindOfClass:NSArray.class] ? a : nil;
}
static void KCSave(NSArray *a) {
  SecItemDelete((__bridge CFDictionaryRef)KCQuery());
  if (a.count == 0) return;
  NSMutableDictionary *q = [KCQuery() mutableCopy];
  q[(__bridge id)kSecValueData] = [NSJSONSerialization dataWithJSONObject:a options:0 error:nil];
  q[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlock;
  SecItemAdd((__bridge CFDictionaryRef)q, NULL);
}
static NSArray<NSString *> *gURLs = nil; // read the Keychain once, then remember
static NSArray<NSString *> *CalendarURLs(void) {
  if (gURLs) return gURLs;
  NSArray *a = KCLoad();
  NSArray *old = [Defaults() stringArrayForKey:@"calendarURLs"];
  if (!a && old.count) { KCSave(old); a = old; }             // move from the old plain-text spot…
  if (old) [Defaults() removeObjectForKey:@"calendarURLs"];   // …and wipe it there
  gURLs = a ?: @[];
  return gURLs;
}
static void SetCalendarURLs(NSArray *a) { KCSave(a); gURLs = [a copy]; }

static NSString *Theme(void) { return [Defaults() stringForKey:@"theme"] ?: @"auto"; }
static void SetTheme(NSString *t) { [Defaults() setObject:t forKey:@"theme"]; }
static NSDictionary *CalendarColors(void) { return [Defaults() dictionaryForKey:@"calendarColors"] ?: @{}; }
static void SetCalendarColor(NSString *name, NSString *hex) {
  NSMutableDictionary *m = [CalendarColors() mutableCopy];
  m[name] = hex;
  [Defaults() setObject:m forKey:@"calendarColors"];
}
static BOOL Hidden(void) { return [Defaults() boolForKey:@"hidden"]; }
static void SetHidden(BOOL h) { [Defaults() setBool:h forKey:@"hidden"]; }
static NSInteger Months(void) { NSInteger v = [Defaults() integerForKey:@"months"]; return v == 0 ? 3 : v; }
static void SetMonths(NSInteger v) { [Defaults() setInteger:v forKey:@"months"]; }
static NSInteger WeekStart(void) { return [Defaults() objectForKey:@"weekStart"] ? [Defaults() integerForKey:@"weekStart"] : 1; }
static void SetWeekStart(NSInteger v) { [Defaults() setInteger:v forKey:@"weekStart"]; }

#pragma mark - Window that may take keyboard focus (needed for Interact mode)

@interface WallWindow : NSWindow
@end
@implementation WallWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
@end

@interface Wall : NSObject
@property (strong) WallWindow *window;
@property (strong) WKWebView *web;
@property (strong) NSScreen *screen;
@property BOOL ready;
@end
@implementation Wall
@end

#pragma mark - App

@interface AppDelegate : NSObject <NSApplicationDelegate, WKScriptMessageHandler, NSMenuDelegate>
@property (strong) NSMutableArray<Wall *> *walls;
@property (strong) NSStatusItem *statusItem;
@property (strong) NSTimer *timer;
@property BOOL interactive;
@property NSInteger offset;
@property BOOL linkDialogOpen;

@property (copy) NSString *lastPayloadJSON;
@property (copy) NSString *lastSignature;
@property double lastFetchedAt;

@property (strong) NSSlider *slider;
@property (strong) NSTextField *sliderLabel;
@property (strong) NSMenuItem *interactItem, *weekItem, *loginItem, *hideItem;
@property (strong) NSMutableArray<NSMenuItem *> *themeItems;
@property (strong) NSDate *burstUntil;   // check Google more often until this time

@property (copy) NSString *snapshotPath;
@property NSInteger snapshotMonths;
- (void)toggleHidden;
@end

// Called by macOS when ⌃⌥H is pressed, whichever app is in front.
static OSStatus HotKeyPressed(EventHandlerCallRef next, EventRef event, void *userData) {
  AppDelegate *d = (__bridge AppDelegate *)userData;
  dispatch_async(dispatch_get_main_queue(), ^{ [d toggleHidden]; });
  return noErr;
}

@implementation AppDelegate

- (NSURL *)webDir { return [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"web"]; }

- (NSURL *)cacheURL {
  NSURL *dir = [[NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
                URLByAppendingPathComponent:@"Backdrop" isDirectory:YES];
  [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
  return [dir URLByAppendingPathComponent:@"last-calendar.json"];
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
  self.walls = [NSMutableArray array];
  self.lastSignature = @"";

  // Testing helper: Backdrop --snapshot out.png [--months N] [--interactive]
  NSArray *args = NSProcessInfo.processInfo.arguments;
  NSUInteger i = [args indexOfObject:@"--snapshot"];
  if (i != NSNotFound && i + 1 < args.count) {
    self.snapshotPath = args[i + 1];
    NSUInteger j = [args indexOfObject:@"--months"];
    self.snapshotMonths = (j != NSNotFound && j + 1 < args.count) ? [args[j + 1] integerValue] : 3;
    self.interactive = [args containsObject:@"--interactive"];
    [self startSnapshot];
    return;
  }

  [self buildMenu];
  [self loadCache];
  [self buildWalls];

  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(buildWalls)
      name:NSApplicationDidChangeScreenParametersNotification object:nil];
  [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(refreshNow)
      name:NSWorkspaceDidWakeNotification object:nil];
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(appResigned)
      name:NSApplicationDidResignActiveNotification object:nil];

  [self registerHotKey];

  [self refreshNow];
  self.timer = [NSTimer scheduledTimerWithTimeInterval:kRefreshSeconds target:self
      selector:@selector(refreshNow) userInfo:nil repeats:YES];
  // A quicker 15 s check that only runs for 5 min after you click "Add event".
  [NSTimer scheduledTimerWithTimeInterval:15 repeats:YES block:^(NSTimer *t) {
    if (self.burstUntil && [self.burstUntil timeIntervalSinceNow] > 0) [self refreshNow];
  }];

  if (CalendarURLs().count == 0) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self askForLink]; });
  }
}

#pragma mark Windows

- (WKWebView *)makeWebViewWithFrame:(NSRect)frame {
  WKWebViewConfiguration *config = [WKWebViewConfiguration new];
  [config.userContentController addScriptMessageHandler:self name:@"backdrop"];
  WKWebView *web = [[WKWebView alloc] initWithFrame:frame configuration:config];
  web.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  [web loadFileURL:[self.webDir URLByAppendingPathComponent:@"index.html"] allowingReadAccessToURL:self.webDir];
  return web;
}

- (void)buildWalls {
  for (Wall *w in self.walls) {
    [w.web.configuration.userContentController removeScriptMessageHandlerForName:@"backdrop"];
    [w.window orderOut:nil];
  }
  [self.walls removeAllObjects];
  for (NSScreen *screen in NSScreen.screens) {
    WallWindow *win = [[WallWindow alloc] initWithContentRect:screen.frame styleMask:NSWindowStyleMaskBorderless
                                                      backing:NSBackingStoreBuffered defer:NO];
    [win setFrame:screen.frame display:NO];
    win.opaque = YES;
    win.backgroundColor = NSColor.blackColor;
    win.hasShadow = NO;
    win.releasedWhenClosed = NO;
    // Show on every desktop/Space, don't move during Mission Control, skip Cmd-` cycling.
    win.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary |
                             NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorFullScreenNone;
    Wall *wall = [Wall new];
    wall.window = win;
    wall.screen = screen;
    wall.web = [self makeWebViewWithFrame:NSMakeRect(0, 0, screen.frame.size.width, screen.frame.size.height)];
    win.contentView = wall.web;
    [self.walls addObject:wall];
    [self applyLevel:wall];
    if (!Hidden()) [win orderFront:nil];
  }
}

#pragma mark Hide / show (⌃⌥H)

- (void)registerHotKey {
  EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
  InstallApplicationEventHandler(&HotKeyPressed, 1, &spec, (__bridge void *)self, NULL);
  EventHotKeyID hid = { 'BDRP', 1 };
  EventHotKeyRef ref = NULL;
  RegisterEventHotKey(kVK_ANSI_H, controlKey | optionKey, hid, GetApplicationEventTarget(), 0, &ref);
}

- (void)toggleHidden { [self setHiddenMode:!Hidden()]; }

- (void)setHiddenMode:(BOOL)hide {
  SetHidden(hide);
  if (hide && self.interactive) [self setInteractiveMode:NO];
  for (Wall *w in self.walls) {
    if (hide) [w.window orderOut:nil];   // your normal wallpaper shows through
    else [w.window orderFront:nil];
  }
  NSImage *img = [NSImage imageWithSystemSymbolName:hide ? @"calendar.badge.minus" : @"calendar"
                           accessibilityDescription:@"Backdrop"];
  if (img) { img.template = YES; self.statusItem.button.image = img; }
  [self syncMenu];
}

- (void)applyLevel:(Wall *)wall {
  if (self.interactive) {
    // Just above the desktop icons — still below every normal app window.
    wall.window.level = CGWindowLevelForKey(kCGDesktopIconWindowLevelKey) + 1;
    wall.window.ignoresMouseEvents = NO;
  } else {
    // The wallpaper's own layer.
    wall.window.level = CGWindowLevelForKey(kCGDesktopWindowLevelKey);
    wall.window.ignoresMouseEvents = YES;
  }
}

- (NSDictionary *)insetsFor:(NSScreen *)s {
  NSRect f = s.frame, v = s.visibleFrame;
  return @{ @"top": @(NSMaxY(f) - NSMaxY(v)), @"bottom": @(NSMinY(v) - NSMinY(f)),
            @"left": @(NSMinX(v) - NSMinX(f)), @"right": @(NSMaxX(f) - NSMaxX(v)) };
}

#pragma mark Talking to the page

- (NSString *)json:(id)obj {
  NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
  return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"null";
}

- (void)js:(Wall *)wall code:(NSString *)code {
  if (!wall.ready) return;
  [wall.web evaluateJavaScript:code completionHandler:nil];
}
- (void)jsAll:(NSString *)code { for (Wall *w in self.walls) [self js:w code:code]; }

- (NSString *)viewJSON {
  return [self json:@{ @"months": @(Months()), @"offset": @(self.offset), @"weekStart": @(WeekStart()) }];
}

- (void)pushEverythingTo:(Wall *)wall {
  [self js:wall code:[NSString stringWithFormat:@"Backdrop.setInsets(%@)", [self json:[self insetsFor:wall.screen]]]];
  [self js:wall code:[NSString stringWithFormat:@"Backdrop.setTheme(%@[0])", [self json:@[Theme()]]]];
  [self js:wall code:[NSString stringWithFormat:@"Backdrop.setColors(%@)", [self json:CalendarColors()]]];
  [self js:wall code:[NSString stringWithFormat:@"Backdrop.setView(%@)", self.viewJSON]];
  [self js:wall code:[NSString stringWithFormat:@"Backdrop.setInteractive(%@)", self.interactive ? @"true" : @"false"]];
  if (self.lastPayloadJSON) [self js:wall code:[NSString stringWithFormat:@"Backdrop.setData(%@)", self.lastPayloadJSON]];
  else if (CalendarURLs().count == 0) [self js:wall code:@"Backdrop.setData({calendars: []})"];
}

- (void)userContentController:(WKUserContentController *)uc didReceiveScriptMessage:(WKScriptMessage *)message {
  if (![message.body isKindOfClass:NSDictionary.class]) return;
  NSDictionary *body = message.body;
  NSString *type = body[@"type"];
  if ([type isEqualToString:@"ready"]) {
    for (Wall *w in self.walls) if (w.web == message.webView) { w.ready = YES; [self pushEverythingTo:w]; }
  } else if ([type isEqualToString:@"view"]) {
    if (body[@"months"]) SetMonths([body[@"months"] integerValue]);
    if (body[@"offset"]) self.offset = [body[@"offset"] integerValue];
    [self syncMenu];
    // Keep other screens in step with the one that changed.
    for (Wall *w in self.walls) if (w.web != message.webView)
      [self js:w code:[NSString stringWithFormat:@"Backdrop.setView(%@)", self.viewJSON]];
  } else if ([type isEqualToString:@"done"]) {
    [self setInteractiveMode:NO];
  } else if ([type isEqualToString:@"theme"] && [body[@"theme"] isKindOfClass:NSString.class]) {
    [self applyTheme:body[@"theme"] except:message.webView];
  } else if ([type isEqualToString:@"color"] && [body[@"name"] isKindOfClass:NSString.class] && [body[@"color"] isKindOfClass:NSString.class]) {
    SetCalendarColor(body[@"name"], body[@"color"]);
    for (Wall *w in self.walls) if (w.web != message.webView)
      [self js:w code:[NSString stringWithFormat:@"Backdrop.setColors(%@)", [self json:CalendarColors()]]];
  } else if ([type isEqualToString:@"open"] && [body[@"url"] isKindOfClass:NSString.class]) {
    // Only ever open Google Calendar pages from here.
    NSURL *url = [NSURL URLWithString:body[@"url"]];
    if ([url.scheme isEqualToString:@"https"] && [url.host isEqualToString:@"calendar.google.com"]) [self openGoogle:url];
  }
}

#pragma mark Downloading the calendar

- (void)refreshNow {
  NSArray<NSString *> *urls = CalendarURLs();
  if (urls.count == 0) {
    self.lastPayloadJSON = nil;
    [self jsAll:@"Backdrop.setData({calendars: []})"];
    return;
  }
  NSMutableArray *results = [NSMutableArray array];
  for (NSUInteger i = 0; i < urls.count; i++) [results addObject:NSNull.null];
  NSMutableOrderedSet<NSString *> *errors = [NSMutableOrderedSet orderedSet];
  dispatch_group_t group = dispatch_group_create();

  [urls enumerateObjectsUsingBlock:^(NSString *raw, NSUInteger i, BOOL *stop) {
    NSString *s = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([s.lowercaseString hasPrefix:@"webcal://"]) s = [@"https://" stringByAppendingString:[s substringFromIndex:9]];
    NSURL *url = [NSURL URLWithString:s];
    if (!url || !url.host) { [errors addObject:[NSString stringWithFormat:@"Calendar %lu: that link doesn’t look right.", i + 1]]; return; }
    NSURLRequest *req = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:30];
    dispatch_group_enter(group);
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
      dispatch_async(dispatch_get_main_queue(), ^{
        NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (code == 200 && [text containsString:@"BEGIN:VCALENDAR"]) results[i] = text;
        else if (err) [errors addObject:@"Offline — showing the last copy."];
        else [errors addObject:[NSString stringWithFormat:@"Calendar %lu: Google said %ld. Is the link still valid?", i + 1, (long)code]];
        dispatch_group_leave(group);
      });
    }] resume];
  }];

  dispatch_group_notify(group, dispatch_get_main_queue(), ^{
    NSMutableArray *got = [NSMutableArray array];
    for (id r in results) if (r != NSNull.null) [got addObject:r];
    NSArray *errs = errors.array;
    BOOL complete = got.count == urls.count;
    if (complete || (!self.lastPayloadJSON && got.count > 0)) {
      self.lastFetchedAt = NSDate.date.timeIntervalSince1970 * 1000;
      NSString *sig = [self sha256:[got componentsJoinedByString:@"\n--next-calendar--\n"]];
      if (![sig isEqualToString:self.lastSignature]) {
        // Something changed (or first load) → redraw.
        self.lastSignature = sig;
        NSMutableArray *cals = [NSMutableArray array];
        for (NSString *ics in got) [cals addObject:@{ @"ics": ics }];
        self.lastPayloadJSON = [self json:@{ @"calendars": cals, @"fetchedAt": @(self.lastFetchedAt), @"errors": errs }];
        [self saveCache];
        [self jsAll:[NSString stringWithFormat:@"Backdrop.setData(%@)", self.lastPayloadJSON]];
        return;
      }
    }
    // Nothing new: just update the "updated at" / error text.
    NSMutableDictionary *status = [@{ @"errors": errs } mutableCopy];
    if (complete) status[@"fetchedAt"] = @(self.lastFetchedAt);
    [self jsAll:[NSString stringWithFormat:@"Backdrop.setStatus(%@)", [self json:status]]];
  });
}

- (NSString *)sha256:(NSString *)s {
  NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
  unsigned char h[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(d.bytes, (CC_LONG)d.length, h);
  NSMutableString *out = [NSMutableString string];
  for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [out appendFormat:@"%02x", h[i]];
  return out;
}

// Keep the last good copy on disk so the wallpaper shows events straight away after a restart or offline.
- (void)saveCache {
  [[self.lastPayloadJSON dataUsingEncoding:NSUTF8StringEncoding] writeToURL:self.cacheURL atomically:YES];
}
- (void)loadCache {
  if (CalendarURLs().count == 0) return;
  NSData *d = [NSData dataWithContentsOfURL:self.cacheURL];
  if (d) self.lastPayloadJSON = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}

#pragma mark Menu bar

- (NSMenuItem *)item:(NSString *)title action:(SEL)action key:(NSString *)key {
  NSMenuItem *i = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key];
  i.target = self;
  return i;
}

- (void)buildMenu {
  self.statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
  NSImage *img = [NSImage imageWithSystemSymbolName:@"calendar" accessibilityDescription:@"Backdrop"];
  if (img) { img.template = YES; self.statusItem.button.image = img; }
  else self.statusItem.button.title = @"▦";

  NSMenu *menu = [NSMenu new];
  menu.delegate = self;
  NSMenuItem *title = [[NSMenuItem alloc] initWithTitle:@"Backdrop" action:nil keyEquivalent:@""];
  title.enabled = NO;
  [menu addItem:title];

  // The months slider lives right inside the menu.
  NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 240, 54)];
  self.sliderLabel = [NSTextField labelWithString:@""];
  self.sliderLabel.frame = NSMakeRect(20, 30, 200, 18);
  self.sliderLabel.font = [NSFont systemFontOfSize:13];
  self.slider = [NSSlider sliderWithValue:Months() minValue:1 maxValue:12 target:self action:@selector(sliderMoved)];
  self.slider.frame = NSMakeRect(18, 6, 204, 22);
  self.slider.numberOfTickMarks = 12;
  self.slider.allowsTickMarkValuesOnly = YES;
  self.slider.continuous = YES;
  [box addSubview:self.sliderLabel];
  [box addSubview:self.slider];
  NSMenuItem *sliderItem = [NSMenuItem new];
  sliderItem.view = box;
  [menu addItem:sliderItem];

  // Hide/show — the ⌃⌥H shown here works from any app, not just this menu.
  self.hideItem = [self item:@"Hide calendar" action:@selector(toggleHidden) key:@"h"];
  self.hideItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
  [menu addItem:self.hideItem];
  [menu addItem:[self item:@"Add event in Google Calendar…" action:@selector(addEventToday) key:@"n"]];
  [menu addItem:NSMenuItem.separatorItem];

  [menu addItem:[self item:@"◀  Earlier month" action:@selector(earlier) key:@"["]];
  [menu addItem:[self item:@"This month" action:@selector(thisMonth) key:@"0"]];
  [menu addItem:[self item:@"Later month  ▶" action:@selector(later) key:@"]"]];
  [menu addItem:NSMenuItem.separatorItem];
  self.interactItem = [self item:@"Interact with calendar" action:@selector(toggleInteractive) key:@"i"];
  [menu addItem:self.interactItem];
  [menu addItem:[self item:@"Refresh now" action:@selector(refreshNow) key:@"r"]];
  self.weekItem = [self item:@"Week starts on Monday" action:@selector(toggleWeekStart) key:@""];
  [menu addItem:self.weekItem];

  // Theme submenu
  NSMenuItem *themeParent = [[NSMenuItem alloc] initWithTitle:@"Theme" action:nil keyEquivalent:@""];
  NSMenu *themeMenu = [NSMenu new];
  self.themeItems = [NSMutableArray array];
  for (int i = 0; i < kThemeCount; i++) {
    NSMenuItem *t = [self item:kThemeNames[i] action:@selector(pickTheme:) key:@""];
    t.representedObject = kThemes[i];
    [themeMenu addItem:t];
    [self.themeItems addObject:t];
    if (i == 0) [themeMenu addItem:NSMenuItem.separatorItem];
  }
  themeParent.submenu = themeMenu;
  [menu addItem:themeParent];
  NSMenuItem *colorTip = [[NSMenuItem alloc] initWithTitle:@"Tip: in Interact mode, click a calendar’s dot to recolour it" action:nil keyEquivalent:@""];
  colorTip.enabled = NO;
  [menu addItem:colorTip];
  [menu addItem:NSMenuItem.separatorItem];
  [menu addItem:[self item:@"Set Google Calendar link…" action:@selector(askForLink) key:@","]];
  [menu addItem:[self item:@"How do I find my link?" action:@selector(openHelp) key:@""]];
  self.loginItem = [self item:@"Open at login" action:@selector(toggleLogin) key:@""];
  [menu addItem:self.loginItem];
  [menu addItem:NSMenuItem.separatorItem];
  [menu addItem:[self item:@"Quit Backdrop" action:@selector(quit) key:@"q"]];

  self.statusItem.menu = menu;
  if (Hidden()) {
    NSImage *h = [NSImage imageWithSystemSymbolName:@"calendar.badge.minus" accessibilityDescription:@"Backdrop"];
    if (h) { h.template = YES; self.statusItem.button.image = h; }
  }
  [self syncMenu];
}

- (void)pickTheme:(NSMenuItem *)sender { [self applyTheme:sender.representedObject except:nil]; }

- (void)applyTheme:(NSString *)theme except:(WKWebView *)skip {
  SetTheme(theme);
  for (Wall *w in self.walls) if (w.web != skip)
    [self js:w code:[NSString stringWithFormat:@"Backdrop.setTheme(%@[0])", [self json:@[theme]]]];
  [self syncMenu];
}

// Open Google Calendar, then check for the new event every 15 s for 5 minutes.
- (void)openGoogle:(NSURL *)url {
  [NSWorkspace.sharedWorkspace openURL:url];
  self.burstUntil = [NSDate dateWithTimeIntervalSinceNow:300];
}

- (void)addEventToday {
  [self openGoogle:[NSURL URLWithString:@"https://calendar.google.com/calendar/render?action=TEMPLATE"]];
}

- (void)menuWillOpen:(NSMenu *)menu { [self syncMenu]; }

- (void)syncMenu {
  self.slider.integerValue = Months();
  self.sliderLabel.stringValue = [NSString stringWithFormat:@"Months shown: %ld", (long)Months()];
  self.interactItem.state = self.interactive ? NSControlStateValueOn : NSControlStateValueOff;
  self.weekItem.state = WeekStart() == 1 ? NSControlStateValueOn : NSControlStateValueOff;
  self.hideItem.title = Hidden() ? @"Show calendar" : @"Hide calendar";
  for (NSMenuItem *t in self.themeItems)
    t.state = [t.representedObject isEqualToString:Theme()] ? NSControlStateValueOn : NSControlStateValueOff;
  self.loginItem.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)pushView {
  [self jsAll:[NSString stringWithFormat:@"Backdrop.setView(%@)", self.viewJSON]];
  [self syncMenu];
}

- (void)sliderMoved {
  NSInteger n = self.slider.integerValue;
  if (n == Months()) return;
  SetMonths(n);
  [self pushView];
}
- (void)earlier { self.offset -= 1; [self pushView]; }
- (void)later { self.offset += 1; [self pushView]; }
- (void)thisMonth { self.offset = 0; [self pushView]; }
- (void)toggleWeekStart { SetWeekStart(WeekStart() == 1 ? 0 : 1); [self pushView]; }
- (void)toggleInteractive { [self setInteractiveMode:!self.interactive]; }

- (void)setInteractiveMode:(BOOL)on {
  self.interactive = on;
  for (Wall *w in self.walls) [self applyLevel:w];
  [self jsAll:[NSString stringWithFormat:@"Backdrop.setInteractive(%@)", on ? @"true" : @"false"]];
  if (on) {
    [NSApp activateIgnoringOtherApps:YES];
    NSPoint mouse = NSEvent.mouseLocation;
    Wall *target = self.walls.firstObject;
    for (Wall *w in self.walls) if (NSMouseInRect(mouse, w.screen.frame, NO)) target = w;
    [target.window makeKeyAndOrderFront:nil];
  } else {
    for (Wall *w in self.walls) [w.window orderFront:nil];
  }
  [self syncMenu];
}

// Clicking into another app ends Interact mode, so the calendar drops back behind everything.
- (void)appResigned {
  if (self.interactive && !self.linkDialogOpen) [self setInteractiveMode:NO];
}

- (void)askForLink {
  self.linkDialogOpen = YES;
  [NSApp activateIgnoringOtherApps:YES];
  NSAlert *alert = [NSAlert new];
  alert.messageText = @"Your Google Calendar link";
  alert.informativeText =
    @"In Google Calendar on the web: ⚙︎ Settings → click your calendar on the left → "
    @"“Integrate calendar” → copy “Secret address in iCal format”.\n\n"
    @"Paste it below. For more than one calendar, put one link per line.\n"
    @"Keep this link private — anyone with it can read that calendar.";
  NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 440, 90)];
  scroll.hasVerticalScroller = YES;
  scroll.borderType = NSBezelBorder;
  NSTextView *text = [[NSTextView alloc] initWithFrame:scroll.bounds];
  text.richText = NO;
  text.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
  text.automaticQuoteSubstitutionEnabled = NO;
  text.automaticLinkDetectionEnabled = NO;
  text.autoresizingMask = NSViewWidthSizable;
  text.string = [CalendarURLs() componentsJoinedByString:@"\n"];
  scroll.documentView = text;
  alert.accessoryView = scroll;
  [alert addButtonWithTitle:@"Save"];
  [alert addButtonWithTitle:@"Cancel"];
  alert.window.initialFirstResponder = text;
  NSModalResponse r = [alert runModal];
  self.linkDialogOpen = NO;
  if (r != NSAlertFirstButtonReturn) return;

  NSMutableArray *links = [NSMutableArray array];
  for (NSString *part in [text.string componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet])
    if (part.length) [links addObject:part];
  SetCalendarURLs(links);
  self.lastSignature = @"";
  self.lastPayloadJSON = nil;
  if (links.count == 0) [NSFileManager.defaultManager removeItemAtURL:self.cacheURL error:nil];
  [self refreshNow];
}

- (void)openHelp {
  [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://support.google.com/calendar/answer/37648"]];
}

- (void)toggleLogin {
  NSError *err = nil;
  if (SMAppService.mainAppService.status == SMAppServiceStatusEnabled) [SMAppService.mainAppService unregisterAndReturnError:&err];
  else [SMAppService.mainAppService registerAndReturnError:&err];
  if (err) {
    NSAlert *a = [NSAlert new];
    a.messageText = @"Couldn’t change the login setting";
    a.informativeText = err.localizedDescription;
    [a runModal];
  }
  [self syncMenu];
}

- (void)quit { [NSApp terminate:nil]; }

#pragma mark Snapshot mode (testing only — renders the demo to a PNG and exits)

- (void)startSnapshot {
  NSRect frame = NSMakeRect(-10000, -10000, 1728, 1117);
  WallWindow *win = [[WallWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless
                                                    backing:NSBackingStoreBuffered defer:NO];
  Wall *wall = [Wall new];
  wall.window = win;
  wall.screen = NSScreen.mainScreen;
  wall.web = [self makeWebViewWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
  win.contentView = wall.web;
  [win orderFront:nil];
  // Note: no "ready" wiring here on purpose — snapshot only ever shows demo data.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    wall.ready = YES;
    [self js:wall code:@"Backdrop.setInsets({top:33,bottom:70,left:0,right:0})"];
    NSArray *argv = NSProcessInfo.processInfo.arguments;
    NSUInteger ti = [argv indexOfObject:@"--theme"];
    if (ti != NSNotFound && ti + 1 < argv.count)
      [self js:wall code:[NSString stringWithFormat:@"Backdrop.setTheme(%@[0])", [self json:@[argv[ti + 1]]]]];
    [self js:wall code:[NSString stringWithFormat:@"Backdrop.setView({months:%ld,offset:0,weekStart:1})", (long)self.snapshotMonths]];
    [self js:wall code:[NSString stringWithFormat:@"Backdrop.setInteractive(%@)", self.interactive ? @"true" : @"false"]];
    // Optional: --ics file.ics renders a local calendar file instead of the demo.
    NSArray *args = NSProcessInfo.processInfo.arguments;
    NSUInteger k = [args indexOfObject:@"--ics"];
    if (k != NSNotFound && k + 1 < args.count) {
      NSString *ics = [NSString stringWithContentsOfFile:args[k + 1] encoding:NSUTF8StringEncoding error:nil] ?: @"";
      [self js:wall code:[NSString stringWithFormat:@"Backdrop.setData(%@)",
        [self json:@{ @"calendars": @[ @{ @"ics": ics } ], @"fetchedAt": @(NSDate.date.timeIntervalSince1970 * 1000), @"errors": @[] }]]];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      [wall.web takeSnapshotWithConfiguration:nil completionHandler:^(NSImage *image, NSError *e) {
        NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:image.TIFFRepresentation];
        [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:self.snapshotPath atomically:YES];
        exit(0);
      }];
    });
  });
  self.walls = [NSMutableArray arrayWithObject:wall];
}

@end

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    NSApplication *app = NSApplication.sharedApplication;
    AppDelegate *delegate = [AppDelegate new];
    app.delegate = delegate;
    app.activationPolicy = NSApplicationActivationPolicyAccessory; // menu-bar app: no Dock icon
    [app run];
  }
  return 0;
}
