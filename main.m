// Copyright (c) 2026 Ali Razavi. All rights reserved. Owned and controlled solely by Ali Razavi. Terms: see LICENSE.
// DockBar 1.4.2: a copy of the Mac's Dock on the second screen, and a lock that keeps the real Dock on the main one.
// - Runs only while a second screen is connected: it quits itself as soon as only one screen is left.
//   A launchd agent (installed by "Install DockBar.command") starts it again when the screens change.
// - The real Dock stays on the main display (the one with the menu bar). The pointer is held 3 pt above the
//   bottom edge of the other screens, so the Dock never gets the push that moves it. Needs Accessibility permission.
// - The copy reads the Dock's own settings (icon size, magnification, dots, launch bounce) and imitates its feel:
//   glass background, name label on hover (no highlight), press darkening, bounce while an app opens,
//   click-and-hold or right-click menu, icons sliding in and out. Idle CPU is zero: nothing runs between events
//   except a 0.5 s check for maximised windows and a 3 s check of the Dock's settings.
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <ApplicationServices/ApplicationServices.h>
#include <dlfcn.h>
#include <fcntl.h>

// ---------- feel: every tunable number in one place ----------
static const CGFloat kPitchDiv   = 12;    // icon pitch = T + round(T / kPitchDiv)
static const CGFloat kSideInsetK = 0.15;  // side padding = round(T * k)
static const CGFloat kIconLift   = 2;     // icon sits this much above the vertical centre (room for the dot)
static const CGFloat kRadiusK    = 0.28;  // corner radius = round(bar height * k)
static const CGFloat kTintLight  = 0.06, kTintDark = 0.08;   // glassier than the spec's 0.15 (Ali: more see-through)
static const CGFloat kSepHeightK = 0.70, kSepSlotK = 0.25;
static const CGFloat kDot = 4, kDotCenterY = 4, kDotFade = 0.15;
static const CGFloat kLabelFont = 13, kLabelPadX = 10, kLabelPadY = 5, kLabelRadius = 7, kLabelGap = 6, kLabelMargin = 6;
static const CGFloat kLabelArrowW = 12, kLabelArrowH = 6;
static const BOOL    kLabelArrow = YES;   // set NO if the real Dock's label has no little pointer
static const CGFloat kMagRadiusK = 2.5, kMagIn = 0.12, kMagOut = 0.20;
static const CGFloat kPressAlpha = 0.5;
static const CGFloat kBounceK = 0.5, kBounceHalf = 0.30, kBounceTimeout = 15;
static const CGFloat kHold = 0.5, kHoldSlop = 4;
static const CGFloat kSlide = 0.25;
static const CGFloat kMenuGap = 8;
static const CGFloat kFPS = 60;
#define CLAMP 3.0      // points kept free above the bottom edge of the other screens (raise to 4 if the Dock slips through)
#define MAXD 16

// ---------- the real Dock's settings ----------
static CGFloat gT = 48, gBarH = 64, gLarge = 48;   // icon size, bar height, magnified size
static BOOL gMag = NO, gDots = YES, gAnim = YES;
static void readDock(void) {
  CFPreferencesAppSynchronize(CFSTR("com.apple.dock"));
  NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:@"com.apple.dock"];
  CGFloat tile = [d objectForKey:@"tilesize"] ? [d doubleForKey:@"tilesize"] : 48;
  if (tile < 16 || tile > 128) tile = 48;
  // Height: the space the Dock keeps free on the main screen (where maximised windows stop); if it hides itself,
  // its icon size plus padding.
  NSScreen *m = NSScreen.screens.firstObject;
  CGFloat reserve = m ? m.visibleFrame.origin.y - m.frame.origin.y : 0;
  if (reserve > 20) { gBarH = reserve; gT = MIN(tile, reserve - 14); } else { gBarH = tile + 16; gT = tile; }
  if (gT < 16) gT = 16;
  gMag = [d boolForKey:@"magnification"];
  gLarge = [d objectForKey:@"largesize"] ? [d doubleForKey:@"largesize"] : 64;
  if (gLarge > 128) gLarge = 128;
  if (!gMag || gLarge <= gT) { gMag = NO; gLarge = gT; }
  gDots = [d objectForKey:@"show-process-indicators"] ? [d boolForKey:@"show-process-indicators"] : YES;
  gAnim = [d objectForKey:@"launchanim"] ? [d boolForKey:@"launchanim"] : YES;
}
static CGFloat pitch(void) { return gT + round(gT / kPitchDiv); }

// ---------- Dock lock: keep the pointer off the bottom rows of the guarded screens ----------
static CGRect gAll[MAXD]; static int gAllN = 0;    // every active display, global CG points (top-left origin, y down)
static int gGuard[MAXD]; static int gGuardN = 0;   // indexes of the displays that are not the main one
static CFMachPortRef gTap = NULL; static CFRunLoopSourceRef gSrc = NULL;
static CFAbsoluteTime gLastWarp = 0; static CGEventSourceRef gEvSrc = NULL;
static int gDisplays = 0;                          // active displays, not counting mirrors of the main one

static void rebuildGeometry(void) {
  CGDirectDisplayID ids[MAXD]; uint32_t n = 0;
  if (CGGetActiveDisplayList(MAXD, ids, &n) != kCGErrorSuccess) n = 0;
  CGDirectDisplayID anchor = CGMainDisplayID();
  CGRect a = CGDisplayBounds(anchor);
  int all = 0, guard = 0;
  for (uint32_t i = 0; i < n && all < MAXD; i++) {
    CGRect r = CGDisplayBounds(ids[i]);
    gAll[all] = r;
    if (ids[i] != anchor && !CGRectEqualToRect(r, a)) gGuard[guard++] = all;
    all++;
  }
  gAllN = all; gGuardN = guard; gDisplays = 1 + guard;
}
static CGEventRef tapped(CGEventTapProxy proxy, CGEventType type, CGEventRef e, void *info) {
  if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
    if (gTap) CGEventTapEnable(gTap, true);
    return e;
  }
  CGPoint p = CGEventGetLocation(e);
  // Sideways into a screen of a different height: where the neighbour doesn't reach, macOS stops the pointer at
  // the edge. Carry it across onto the neighbour at the same relative height instead.
  int64_t dx = CGEventGetIntegerValueField(e, kCGMouseEventDeltaX);
  if (dx != 0) {
    for (int i = 0; i < gAllN; i++) {
      CGRect r = gAll[i];
      if (p.x < r.origin.x - 0.5 || p.x > r.origin.x + r.size.width + 0.5 || p.y < r.origin.y || p.y >= r.origin.y + r.size.height) continue;
      BOOL left = dx < 0 && p.x <= r.origin.x + 1, right = dx > 0 && p.x >= r.origin.x + r.size.width - 1;
      if (!left && !right) break;
      CGFloat edge = left ? r.origin.x : r.origin.x + r.size.width;
      int target = -1;
      for (int j = 0; j < gAllN; j++) {
        if (j == i) continue;
        CGRect t = gAll[j];
        if (fabs((left ? t.origin.x + t.size.width : t.origin.x) - edge) >= 1) continue;
        if (p.y >= t.origin.y && p.y < t.origin.y + t.size.height) { target = -2; break; }   // macOS crosses here itself
        if (target == -1) target = j;
      }
      if (target < 0) break;
      CGRect t = gAll[target];
      CGFloat ny = t.origin.y + (p.y - r.origin.y) / r.size.height * t.size.height;
      CGFloat top = t.origin.y, bottom = t.origin.y + t.size.height - 1;
      for (int k = 0; k < gGuardN; k++) if (gGuard[k] == target) bottom = t.origin.y + t.size.height - CLAMP - 0.5;
      if (ny < top) ny = top;
      if (ny > bottom) ny = bottom;
      CGPoint q = CGPointMake(left ? t.origin.x + t.size.width - 1 : t.origin.x + 1, ny);
      CGEventSetLocation(e, q);
      CGWarpMouseCursorPosition(q); CGAssociateMouseAndMouseCursorPosition(true);
      gLastWarp = CFAbsoluteTimeGetCurrent();
      return e;
    }
  }
  for (int k = 0; k < gGuardN; k++) {
    CGRect r = gAll[gGuard[k]];
    CGFloat maxY = r.origin.y + r.size.height;
    if (p.x < r.origin.x || p.x >= r.origin.x + r.size.width || p.y < r.origin.y || p.y > maxY) continue;
    CGFloat lim = maxY - CLAMP;
    if (p.y <= lim) return e;
    CGPoint below = CGPointMake(p.x, maxY + 1);            // another screen right below? let the pointer cross
    for (int j = 0; j < gAllN; j++) if (CGRectContainsPoint(gAll[j], below)) return e;
    p.y = lim;                                             // only the height changes; sideways stays smooth
    CGEventSetLocation(e, p);
    if (CGEventGetIntegerValueField(e, kCGMouseEventDeltaY) > 0) CGEventSetIntegerValueField(e, kCGMouseEventDeltaY, 0);
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gLastWarp > 0.05) {                          // put the real cursor back only if it went too low
      CGEventRef cur = CGEventCreate(NULL);
      CGFloat cy = cur ? CGEventGetLocation(cur).y : p.y;
      if (cur) CFRelease(cur);
      if (cy > lim) { CGWarpMouseCursorPosition(p); CGAssociateMouseAndMouseCursorPosition(true); gLastWarp = now; }
    }
    return e;
  }
  return e;
}
static BOOL tapStart(void) {
  if (gTap) return YES;
  if (!gEvSrc) gEvSrc = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
  if (gEvSrc) CGEventSourceSetLocalEventsSuppressionInterval(gEvSrc, 0.0);   // no input freeze after a warp
  void (*legacy)(CFTimeInterval) = (void (*)(CFTimeInterval))dlsym(RTLD_DEFAULT, "CGSetLocalEventsSuppressionInterval");
  if (legacy) legacy(0.0);
  CGEventMask m = CGEventMaskBit(kCGEventMouseMoved) | CGEventMaskBit(kCGEventLeftMouseDragged) |
                  CGEventMaskBit(kCGEventRightMouseDragged) | CGEventMaskBit(kCGEventOtherMouseDragged);
  gTap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, m, tapped, NULL);
  if (!gTap) return NO;
  gSrc = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, gTap, 0);
  CFRunLoopAddSource(CFRunLoopGetMain(), gSrc, kCFRunLoopCommonModes);
  CGEventTapEnable(gTap, true);
  return YES;
}
static void tapStop(void) {
  if (!gTap) return;
  CGEventTapEnable(gTap, false);
  if (gSrc) { CFRunLoopRemoveSource(CFRunLoopGetMain(), gSrc, kCFRunLoopCommonModes); CFRelease(gSrc); gSrc = NULL; }
  CFMachPortInvalidate(gTap); CFRelease(gTap); gTap = NULL;
}
static void displaysChanged(CGDirectDisplayID d, CGDisplayChangeSummaryFlags flags, void *info) {
  if (flags & kCGDisplayBeginConfigurationFlag) return;
  rebuildGeometry();
  if (gDisplays < 2) { tapStop(); [NSApp terminate:nil]; }   // second screen gone: quit, use nothing
}

// ---------- helpers ----------
static BOOL isDark(NSAppearance *a) {
  return [[a bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]]
          isEqualToString:NSAppearanceNameDarkAqua];
}
static CGFloat ease(CGFloat t) { t = t < 0 ? 0 : t > 1 ? 1 : t; return t * t * (3 - 2 * t); }
static NSMutableDictionary *gIconCache;
// The app icon rendered once at full resolution, as a CGImage (kept alive by the cache).
static id iconImage(NSURL *u, CGFloat pts, CGFloat scale) {
  NSInteger px = (NSInteger)ceil(pts * scale);
  NSString *key = [NSString stringWithFormat:@"%@#%ld", u.path, (long)px];
  if (!gIconCache) gIconCache = [NSMutableDictionary dictionary];
  id hit = gIconCache[key]; if (hit) return hit;
  NSImage *ic = [[NSWorkspace sharedWorkspace] iconForFile:u.path];
  NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:px pixelsHigh:px
      bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
  if (!rep) return nil;
  [NSGraphicsContext saveGraphicsState];
  NSGraphicsContext *g = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
  g.imageInterpolation = NSImageInterpolationHigh;
  NSGraphicsContext.currentContext = g;
  [ic drawInRect:NSMakeRect(0, 0, px, px) fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1];
  [NSGraphicsContext restoreGraphicsState];
  id img = (__bridge id)rep.CGImage;
  if (img) gIconCache[key] = img;
  return img;
}

// The Trash: full or empty, like the real Dock. Reading ~/.Trash can be refused by macOS privacy rules; then it shows empty.
static BOOL trashFull(void) {
  NSArray *c = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[NSHomeDirectory() stringByAppendingPathComponent:@".Trash"] error:nil];
  for (NSString *f in c) if (![f isEqualToString:@".DS_Store"]) return YES;
  return NO;
}
static id trashImage(CGFloat pts, CGFloat scale) {
  BOOL full = trashFull();
  NSInteger px = (NSInteger)ceil(pts * scale);
  NSString *key = [NSString stringWithFormat:@"trash-%d#%ld", full, (long)px];
  if (!gIconCache) gIconCache = [NSMutableDictionary dictionary];
  id hit = gIconCache[key]; if (hit) return hit;
  NSImage *ic = [NSImage imageNamed:full ? NSImageNameTrashFull : NSImageNameTrashEmpty];
  if (!ic) return nil;
  NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:px pixelsHigh:px
      bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
  if (!rep) return nil;
  [NSGraphicsContext saveGraphicsState];
  NSGraphicsContext *g = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
  g.imageInterpolation = NSImageInterpolationHigh;
  NSGraphicsContext.currentContext = g;
  [ic drawInRect:NSMakeRect(0, 0, px, px) fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1];
  [NSGraphicsContext restoreGraphicsState];
  id img = (__bridge id)rep.CGImage;
  if (img) gIconCache[key] = img;
  return img;
}

// ---------- the name label shown on hover ----------
@interface Label : NSPanel
@property (strong) NSVisualEffectView *fx; @property (strong) NSTextField *text;
+ (Label *)shared;
- (void)show:(NSString *)name above:(NSRect)icon on:(NSScreen *)scr;
- (void)hide;
@end
@implementation Label
+ (Label *)shared { static Label *l; if (!l) l = [Label new]; return l; }
- (instancetype)init {
  self = [super initWithContentRect:NSMakeRect(0, 0, 80, 30) styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                            backing:NSBackingStoreBuffered defer:YES];
  self.level = NSPopUpMenuWindowLevel; self.ignoresMouseEvents = YES; self.opaque = NO; self.hasShadow = YES;
  self.backgroundColor = NSColor.clearColor; self.releasedWhenClosed = NO;
  self.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary |
                            NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;
  self.fx = [[NSVisualEffectView alloc] initWithFrame:self.contentView.bounds];
  self.fx.material = NSVisualEffectMaterialToolTip; self.fx.state = NSVisualEffectStateActive;
  self.fx.blendingMode = NSVisualEffectBlendingModeBehindWindow;
  self.fx.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  self.contentView = self.fx;
  self.text = [NSTextField labelWithString:@""];
  self.text.font = [NSFont systemFontOfSize:kLabelFont weight:NSFontWeightMedium];
  self.text.textColor = NSColor.labelColor;
  [self.fx addSubview:self.text];
  return self;
}
// Shows "name" centred above an icon (screen coordinates). No delay, no fade; reused while sliding along icons.
- (void)show:(NSString *)name above:(NSRect)icon on:(NSScreen *)scr {
  self.text.stringValue = name ?: @"";
  [self.text sizeToFit];
  NSSize t = self.text.frame.size;
  CGFloat ah = kLabelArrow ? kLabelArrowH : 0;
  CGFloat w = ceil(t.width + 2 * kLabelPadX), h = ceil(t.height + 2 * kLabelPadY) + ah;
  CGFloat cx = NSMidX(icon);
  NSRect sf = scr.frame;
  CGFloat x = MIN(MAX(round(cx - w / 2), NSMinX(sf) + kLabelMargin), NSMaxX(sf) - kLabelMargin - w);
  CGFloat y = NSMaxY(icon) + kLabelGap;
  [self setFrame:NSMakeRect(x, y, w, h) display:NO];
  self.text.frame = NSMakeRect(kLabelPadX, ah + kLabelPadY, ceil(t.width), ceil(t.height));
  // Rounded body plus a small pointer at the icon's centre, as the shape of the glass.
  CGFloat ax = MIN(MAX(cx - x, kLabelRadius + kLabelArrowW / 2), w - kLabelRadius - kLabelArrowW / 2);
  NSImage *mask = [NSImage imageWithSize:NSMakeSize(w, h) flipped:NO drawingHandler:^BOOL(NSRect r) {
    [NSColor.blackColor set];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(0, ah, w, h - ah) xRadius:kLabelRadius yRadius:kLabelRadius] fill];
    if (ah > 0) {
      NSBezierPath *p = [NSBezierPath bezierPath];
      [p moveToPoint:NSMakePoint(ax - kLabelArrowW / 2, ah)]; [p lineToPoint:NSMakePoint(ax, 0)];
      [p lineToPoint:NSMakePoint(ax + kLabelArrowW / 2, ah)]; [p closePath]; [p fill];
    }
    return YES;
  }];
  self.fx.maskImage = mask;
  [self orderFrontRegardless];
}
- (void)hide { [self orderOut:nil]; }
@end

@protocol FitsWindow - (void)fitWindow; @end

// ---------- one icon (or the divider) ----------
@interface DTile : NSObject
@property (strong) NSURL *url; @property (copy) NSString *bid, *name, *key, *kind; @property BOOL sep, running, dying;
@property CGFloat appear, appearTarget;           // 0..1, slides the tile in and out
@property CGFloat scale;                          // magnification
@property NSRect slot;                            // current slot in bar coordinates (for hit testing)
@property NSRect iconRect;
@property (strong) CALayer *icon, *dot, *press, *line;
@property (strong) id image;
@property BOOL bouncing; @property CFTimeInterval bounceStart;
@end
@implementation DTile @end

// ---------- the bar's content: background, icons, mouse handling ----------
@interface BarView : NSView
@property (strong) NSView *glass;                 // NSGlassEffectView (macOS 26) or NSVisualEffectView
@property (strong) CALayer *tint, *solid; @property (strong) CAShapeLayer *innerStroke, *outerStroke;
@property (strong) NSMutableArray<DTile *> *tiles;
@property CGFloat magA, magTarget; @property CGFloat mouseX; @property BOOL mouseIn;
@property (strong) NSTimer *clock; @property CFTimeInterval lastTick;
@property (weak) DTile *hover, *down; @property NSPoint downAt; @property BOOL downInside, menuShown;
@property (strong) NSTimer *holdTimer;
@property (strong) NSTrackingArea *track;
- (void)setItems:(NSArray<NSDictionary *> *)items animated:(BOOL)anim;
- (void)layoutTiles;
- (void)refreshTrash;
- (void)bounceURL:(NSURL *)u on:(BOOL)on;
- (CGFloat)neededWidth;
- (CGFloat)neededHeight;
@end
// An app the Dock shows as open: a normal app that has not quit. One that is still closing no longer counts.
static BOOL inDock(NSRunningApplication *a) {
  return a && !a.terminated && a.activationPolicy == NSApplicationActivationPolicyRegular;
}
@implementation BarView
- (instancetype)initWithFrame:(NSRect)f {
  self = [super initWithFrame:f];
  self.wantsLayer = YES; self.layer.masksToBounds = NO;
  self.tiles = [NSMutableArray array];
  Class glassClass = NSClassFromString(@"NSGlassEffectView");       // Liquid Glass, like the real Dock on macOS 26
  if (glassClass) {
    self.glass = [[glassClass alloc] initWithFrame:NSZeroRect];
  } else {
    NSVisualEffectView *v = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
    v.material = NSVisualEffectMaterialPopover; v.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    v.state = NSVisualEffectStateActive;
    self.glass = v;
  }
  [self addSubview:self.glass];
  self.glass.wantsLayer = YES; self.glass.layer.zPosition = -10;   // the glass always stays under the icons
  self.tint = [CALayer layer]; self.solid = [CALayer layer]; self.solid.hidden = YES;
  self.innerStroke = [CAShapeLayer layer]; self.outerStroke = [CAShapeLayer layer];
  for (CAShapeLayer *s in @[self.innerStroke, self.outerStroke]) { s.fillColor = NULL; s.lineWidth = 0.5; }
  for (CALayer *l in @[self.solid, self.tint]) { if (@available(macOS 10.15, *)) l.cornerCurve = kCACornerCurveContinuous; }
  return self;
}
- (BOOL)isFlipped { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)reduceTransparency { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceTransparency; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self recolor]; }
- (void)recolor {
  BOOL dark = isDark(self.effectiveAppearance), rt = [self reduceTransparency];
  [CATransaction begin]; [CATransaction setDisableActions:YES];
  self.tint.backgroundColor = (dark ? [NSColor colorWithWhite:0 alpha:kTintDark] : [NSColor colorWithWhite:1 alpha:kTintLight]).CGColor;
  self.solid.backgroundColor = (dark ? [NSColor colorWithSRGBRed:0x2B/255.0 green:0x2B/255.0 blue:0x2B/255.0 alpha:1]
                                     : [NSColor colorWithSRGBRed:0xE8/255.0 green:0xE8/255.0 blue:0xE8/255.0 alpha:1]).CGColor;
  self.solid.hidden = !rt; self.glass.hidden = rt; self.tint.hidden = rt;
  self.innerStroke.strokeColor = [NSColor colorWithWhite:1 alpha:dark ? 0.25 : 0.5].CGColor;
  self.outerStroke.strokeColor = [NSColor colorWithWhite:0 alpha:0.15].CGColor;
  NSColor *dot = dark ? [NSColor colorWithWhite:1 alpha:0.8] : [NSColor colorWithWhite:0 alpha:0.65];
  NSColor *line = dark ? [NSColor colorWithWhite:1 alpha:0.3] : [NSColor colorWithWhite:0 alpha:0.2];
  for (DTile *t in self.tiles) { t.dot.backgroundColor = dot.CGColor; t.line.backgroundColor = line.CGColor; }
  [CATransaction commit];
}
// Layer order: tint/solid, then strokes, then icons. Called once after the view is in its window.
- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  if (!self.window) return;
  for (CALayer *l in @[self.solid, self.tint, self.outerStroke, self.innerStroke])
    if (!l.superlayer) [self.layer addSublayer:l];
  [self recolor];
}

// ----- tiles -----
- (void)setItems:(NSArray<NSDictionary *> *)items animated:(BOOL)anim {
  NSMutableDictionary *old = [NSMutableDictionary dictionary];
  for (DTile *t in self.tiles) old[t.key] = t;
  NSMutableArray *next = [NSMutableArray array];
  CGFloat scale = self.window.backingScaleFactor ?: 2;
  for (NSDictionary *d in items) {
    NSString *key = d[@"key"] ?: [d[@"url"] path];
    DTile *t = old[key];
    if (t) { [old removeObjectForKey:key]; t.dying = NO; t.appearTarget = 1; }
    else {
      t = [DTile new]; t.key = key; t.sep = d[@"sep"] != nil; t.scale = 1;
      t.appear = anim ? 0 : 1; t.appearTarget = 1;
      if (t.sep) { t.line = [CALayer layer]; [self.layer addSublayer:t.line]; }
      else {
        t.url = d[@"url"]; t.bid = d[@"bid"]; t.name = d[@"name"]; t.kind = d[@"kind"] ?: @"app";
        t.icon = [CALayer layer]; t.icon.contentsGravity = kCAGravityResizeAspect;
        t.icon.minificationFilter = kCAFilterTrilinear; t.icon.magnificationFilter = kCAFilterLinear;
        t.image = [t.kind isEqualToString:@"trash"] ? trashImage(MAX(gT, gLarge), scale) : iconImage(t.url, MAX(gT, gLarge), scale);
        t.icon.contents = t.image;
        t.press = [CALayer layer]; t.press.backgroundColor = [NSColor colorWithWhite:0 alpha:kPressAlpha].CGColor;
        CALayer *m = [CALayer layer]; m.contents = t.image; m.contentsGravity = kCAGravityResizeAspect;
        t.press.mask = m; t.press.hidden = YES;
        [t.icon addSublayer:t.press];
        t.dot = [CALayer layer]; t.dot.cornerRadius = kDot / 2; t.dot.opacity = 0;
        [self.layer addSublayer:t.icon]; [self.layer addSublayer:t.dot];
      }
    }
    if (!t.sep) {
      BOOL run = [d[@"running"] boolValue];
      if (run != t.running) {
        t.running = run;
        if (run && t.bouncing) [self stopBounce:t];
        [CATransaction begin]; [CATransaction setAnimationDuration:kDotFade];
        t.dot.opacity = run && gDots ? 1 : 0;
        [CATransaction commit];
      } else t.dot.opacity = run && gDots ? 1 : 0;
    }
    [next addObject:t];
  }
  // Tiles that went away slide out where they were.
  for (DTile *t in old.allValues) {
    t.dying = YES; t.appearTarget = 0;
    NSUInteger i = [self.tiles indexOfObject:t];
    NSUInteger at = 0;   // keep it after the tile that preceded it
    for (NSUInteger j = i; j > 0; j--) { NSUInteger k = [next indexOfObject:self.tiles[j - 1]]; if (k != NSNotFound) { at = k + 1; break; } }
    [next insertObject:t atIndex:MIN(at, next.count)];
    if (!anim) t.appear = 0;
  }
  self.tiles = next;
  [self recolor];
  [self kick];
}
- (void)dropDead {
  NSMutableArray *keep = [NSMutableArray array];
  for (DTile *t in self.tiles) {
    if (t.dying && t.appear <= 0.001) { [t.icon removeFromSuperlayer]; [t.dot removeFromSuperlayer]; [t.line removeFromSuperlayer]; }
    else [keep addObject:t];
  }
  self.tiles = keep;
}

// Mirrors the real Dock: the icon bounces while the app is opening, wherever it was opened from.
- (void)bounceURL:(NSURL *)u on:(BOOL)on {
  NSString *k = u.path.stringByStandardizingPath; if (!k) return;
  for (DTile *t in self.tiles) {
    if (t.sep || t.dying || ![t.kind isEqualToString:@"app"]) continue;
    if (![t.url.path.stringByStandardizingPath isEqualToString:k]) continue;
    if (on) [self startBounce:t]; else [self stopBounce:t];
  }
}
- (void)refreshTrash {
  CGFloat scale = self.window.backingScaleFactor ?: 2;
  for (DTile *t in self.tiles) if ([t.kind isEqualToString:@"trash"]) {
    t.image = trashImage(MAX(gT, gLarge), scale);
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    t.icon.contents = t.image; t.press.mask.contents = t.image;
    [CATransaction commit];
  }
}
// ----- geometry -----
// Width the window needs so nothing is clipped, magnified or sliding.
- (CGFloat)neededWidth {
  CGFloat p = pitch(), sepW = round(gT * kSepSlotK), total = 0;
  for (DTile *t in self.tiles) total += t.sep ? sepW : p;
  CGFloat mag = gMag ? ceil((gLarge / gT - 1) * kMagRadiusK * p) + 8 : 0;
  return total + 2 * round(gT * kSideInsetK) + 2 * mag + 4;
}
- (CGFloat)neededHeight { return gBarH + (gMag ? gLarge - gT + 6 : 0); }
- (void)layoutTiles {
  CGFloat T = gT, p = pitch(), inset = round(T * kSideInsetK), sepW = round(T * kSepSlotK), H = gBarH;
  CGFloat W = self.bounds.size.width, ratio = gMag ? gLarge / T : 1, R = kMagRadiusK * p;
  NSUInteger n = self.tiles.count;
  CGFloat rw[n > 0 ? n : 1], w[n > 0 ? n : 1], s[n > 0 ? n : 1];
  CGFloat restTotal = 0;
  for (NSUInteger i = 0; i < n; i++) { DTile *t = self.tiles[i]; rw[i] = (t.sep ? sepW : p) * ease(t.appear); restTotal += rw[i]; }
  CGFloat restLeft = round(W / 2 - restTotal / 2);
  BOOL magOn = gMag && self.magA > 0.001;
  CGFloat mx = MIN(MAX(self.mouseX, restLeft), restLeft + restTotal), x = restLeft, leftSum = 0, total = 0;
  for (NSUInteger i = 0; i < n; i++) {
    DTile *t = self.tiles[i];
    s[i] = 1;
    if (magOn && !t.sep) {
      CGFloat d = fabs(mx - (x + rw[i] / 2));
      s[i] = 1 + self.magA * (ratio - 1) * 0.5 * (1 + cos(M_PI * MIN(d, R) / R));
    }
    w[i] = rw[i] * s[i];
    if (mx >= x + rw[i]) leftSum += w[i]; else if (mx > x && rw[i] > 0) leftSum += w[i] * (mx - x) / rw[i];
    x += rw[i]; total += w[i];
  }
  CGFloat left = magOn ? round(mx - leftSum) : restLeft;
  NSRect bar = NSMakeRect(left - inset, 0, total + 2 * inset, H);
  CGFloat radius = round(H * kRadiusK), baseY = round((H - T) / 2) + kIconLift;
  [CATransaction begin]; [CATransaction setDisableActions:YES];
  self.glass.frame = bar;
  if ([self.glass respondsToSelector:NSSelectorFromString(@"setCornerRadius:")]) [self.glass setValue:@(radius) forKey:@"cornerRadius"];
  else if ([self.glass isKindOfClass:NSVisualEffectView.class]) ((NSVisualEffectView *)self.glass).maskImage = [self maskForRadius:radius];
  for (CALayer *l in @[self.tint, self.solid]) { l.frame = bar; l.cornerRadius = radius; }
  CGPathRef pin = CGPathCreateWithRoundedRect(NSInsetRect(bar, 0.25, 0.25), MAX(radius - 0.25, 0), MAX(radius - 0.25, 0), NULL);
  CGPathRef pout = CGPathCreateWithRoundedRect(NSInsetRect(bar, -0.25, -0.25), radius + 0.25, radius + 0.25, NULL);
  self.innerStroke.path = pin; self.outerStroke.path = pout; CGPathRelease(pin); CGPathRelease(pout);
  x = left;
  for (NSUInteger i = 0; i < n; i++) {
    DTile *t = self.tiles[i]; CGFloat e = ease(t.appear);
    t.slot = NSMakeRect(x, 0, w[i], H); t.scale = s[i];
    if (t.sep) {
      CGFloat lh = round(H * kSepHeightK);
      t.line.frame = NSMakeRect(round(x + w[i] / 2) - 0.5, round((H - lh) / 2), 1, lh); t.line.opacity = e;
    } else {
      CGFloat sz = T * s[i] * e;
      t.iconRect = NSMakeRect(x + (w[i] - sz) / 2, baseY, sz, sz);
      t.icon.frame = t.iconRect; t.icon.opacity = e;
      t.press.frame = t.icon.bounds; t.press.mask.frame = t.icon.bounds;
      t.dot.frame = NSMakeRect(round(x + w[i] / 2 - kDot / 2), kDotCenterY - kDot / 2, kDot, kDot);
    }
    x += w[i];
  }
  [CATransaction commit];
  if (self.hover && !self.down && !self.menuShown) [self showLabel:self.hover];
}
- (NSImage *)maskForRadius:(CGFloat)r {
  static NSImage *cached; static CGFloat cachedR = -1;
  if (cached && cachedR == r) return cached;
  CGFloat side = 2 * r + 1;
  NSImage *img = [NSImage imageWithSize:NSMakeSize(side, side) flipped:NO drawingHandler:^BOOL(NSRect rect) {
    [NSColor.blackColor set];
    [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:r yRadius:r] fill];
    return YES;
  }];
  img.capInsets = NSEdgeInsetsMake(r, r, r, r); img.resizingMode = NSImageResizingModeStretch;
  cached = img; cachedR = r;
  return img;
}

// ----- the animation clock: runs only while something moves -----
- (BOOL)animating {
  if (fabs(self.magA - self.magTarget) > 0.001) return YES;
  for (DTile *t in self.tiles) if (fabs(t.appear - t.appearTarget) > 0.001) return YES;
  return NO;
}
- (void)kick {
  [self layoutTiles];
  if ([self animating] && !self.clock) {
    self.lastTick = CACurrentMediaTime();
    self.clock = [NSTimer timerWithTimeInterval:1.0 / kFPS target:self selector:@selector(step) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:self.clock forMode:NSRunLoopCommonModes];
  }
}
- (void)step {
  CFTimeInterval now = CACurrentMediaTime(), dt = MIN(now - self.lastTick, 0.05); self.lastTick = now;
  CGFloat mRate = dt / (self.magTarget > self.magA ? kMagIn : kMagOut);
  self.magA = self.magTarget > self.magA ? MIN(self.magTarget, self.magA + mRate) : MAX(self.magTarget, self.magA - mRate);
  for (DTile *t in self.tiles) {
    CGFloat r = dt / kSlide;
    t.appear = t.appearTarget > t.appear ? MIN(t.appearTarget, t.appear + r) : MAX(t.appearTarget, t.appear - r);
  }
  [self layoutTiles];
  if (![self animating]) {
    [self.clock invalidate]; self.clock = nil;
    BOOL had = NO; for (DTile *t in self.tiles) if (t.dying) had = YES;
    if (had) { [self dropDead]; [(id<FitsWindow>)self.window fitWindow]; [self layoutTiles]; }
  }
}

// ----- mouse -----
- (void)updateTrackingAreas {
  if (self.track) [self removeTrackingArea:self.track];
  self.track = [[NSTrackingArea alloc] initWithRect:NSZeroRect
      options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingCursorUpdate | NSTrackingActiveAlways | NSTrackingInVisibleRect
        owner:self userInfo:nil];
  [self addTrackingArea:self.track];
  [super updateTrackingAreas];
}
- (DTile *)tileAt:(NSPoint)p {
  if (p.y < 0 || p.y > gBarH + (gMag ? gLarge - gT : 0)) return nil;
  for (DTile *t in self.tiles) {
    if (t.sep || t.dying) continue;
    if (p.x >= NSMinX(t.slot) && p.x < NSMaxX(t.slot) && p.y <= MAX(gBarH, NSMaxY(t.iconRect))) return t;
  }
  return nil;
}
- (void)showLabel:(DTile *)t {
  if (!t) { [[Label shared] hide]; return; }
  NSRect r = [self.window convertRectToScreen:[self convertRect:t.iconRect toView:nil]];
  [[Label shared] show:t.name above:r on:self.window.screen];
}
- (void)track:(NSEvent *)e {
  NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
  BOOL inBar = p.y >= 0 && p.y <= gBarH;
  self.mouseX = p.x;
  if (inBar != self.mouseIn) { self.mouseIn = inBar; self.magTarget = inBar && gMag ? 1 : 0; }
  DTile *t = inBar || self.hover ? [self tileAt:p] : nil;
  if (t != self.hover) { self.hover = t; if (!self.down && !self.menuShown) [self showLabel:t]; }
  [self kick];
}
- (void)mouseEntered:(NSEvent *)e { [self track:e]; }
- (void)mouseMoved:(NSEvent *)e { [NSCursor.arrowCursor set]; [self track:e]; }
// Always the plain arrow: nothing on the bar resizes.
- (void)cursorUpdate:(NSEvent *)e { [NSCursor.arrowCursor set]; }
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:NSCursor.arrowCursor]; }
- (void)mouseExited:(NSEvent *)e {
  self.mouseIn = NO; self.magTarget = 0; self.hover = nil; [[Label shared] hide]; [self kick];
}
- (void)mouseDown:(NSEvent *)e {
  NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
  DTile *t = [self tileAt:p]; if (!t) return;
  self.down = t; self.downAt = p; self.downInside = YES;
  [[Label shared] hide];
  t.press.hidden = NO;
  __weak BarView *me = self;
  self.holdTimer = [NSTimer scheduledTimerWithTimeInterval:kHold repeats:NO block:^(NSTimer *tm) {
    BarView *s = me; if (!s || !s.down) return;
    DTile *d = s.down; d.press.hidden = YES; s.down = nil;
    [s popMenu:d];                                     // click-and-hold opens the menu, no click
  }];
}
- (void)mouseDragged:(NSEvent *)e {
  if (!self.down) return;
  NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
  if (hypot(p.x - self.downAt.x, p.y - self.downAt.y) > kHoldSlop) { [self.holdTimer invalidate]; self.holdTimer = nil; }
  BOOL inside = [self tileAt:p] == self.down;
  if (inside != self.downInside) { self.downInside = inside; self.down.press.hidden = !inside; }
}
- (void)mouseUp:(NSEvent *)e {
  [self.holdTimer invalidate]; self.holdTimer = nil;
  DTile *t = self.down; self.down = nil;
  if (!t) return;
  t.press.hidden = YES;
  NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
  if ([self tileAt:p] != t) return;                    // dragged off: nothing happens
  [self open:t];
}
- (void)rightMouseDown:(NSEvent *)e {
  DTile *t = [self tileAt:[self convertPoint:e.locationInWindow fromView:nil]];
  if (t) [self popMenu:t];
}

// ----- actions -----
- (NSRunningApplication *)appFor:(DTile *)t {
  if (t.bid.length)
    for (NSRunningApplication *a in [NSRunningApplication runningApplicationsWithBundleIdentifier:t.bid]) if (inDock(a)) return a;
  return nil;
}
- (void)open:(DTile *)t {
  if (![t.kind isEqualToString:@"app"]) { if (t.url) [[NSWorkspace sharedWorkspace] openURL:t.url]; return; }   // folder or Trash: open in Finder
  BOOL wasRunning = [self appFor:t] != nil;
  if (!wasRunning && gAnim) [self startBounce:t];
  NSWorkspaceOpenConfiguration *c = [NSWorkspaceOpenConfiguration configuration];
  c.activates = YES;    // opens it, or switches to it and brings back a window if none is open
  __weak BarView *me = self; __weak DTile *wt = t;
  [[NSWorkspace sharedWorkspace] openApplicationAtURL:t.url configuration:c
                                    completionHandler:^(NSRunningApplication *app, NSError *err) {
    dispatch_async(dispatch_get_main_queue(), ^{ DTile *tt = wt; if (tt) [me stopBounce:tt]; });
  }];
}
- (void)startBounce:(DTile *)t {
  if (t.bouncing) return;
  t.bouncing = YES; t.bounceStart = CACurrentMediaTime();
  CAKeyframeAnimation *a = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.y"];
  a.values = @[@0, @(gT * kBounceK), @0]; a.keyTimes = @[@0, @0.5, @1];
  a.timingFunctions = @[[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut],
                        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn]];
  a.duration = 2 * kBounceHalf; a.repeatCount = HUGE_VALF; a.removedOnCompletion = NO;
  [t.icon addAnimation:a forKey:@"bounce"];
  __weak BarView *me = self; __weak DTile *wt = t;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kBounceTimeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    DTile *tt = wt; if (tt) [me stopBounce:tt];
  });
}
// Stops at the end of the current hop, like the real Dock.
- (void)stopBounce:(DTile *)t {
  if (!t.bouncing) return;
  t.bouncing = NO;
  CFTimeInterval cycle = 2 * kBounceHalf, el = CACurrentMediaTime() - t.bounceStart;
  CFTimeInterval left = cycle - fmod(el, cycle);
  __weak DTile *wt = t;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(left * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    DTile *tt = wt; if (tt && !tt.bouncing) [tt.icon removeAnimationForKey:@"bounce"];
  });
}
- (void)popMenu:(DTile *)t {
  NSMenu *m = [[NSMenu alloc] initWithTitle:@""]; m.autoenablesItems = NO;
  if ([t.kind isEqualToString:@"trash"]) {
    NSMenuItem *o = [m addItemWithTitle:@"Open" action:@selector(menuOpen:) keyEquivalent:@""]; o.target = self; o.representedObject = t;
    [m addItem:NSMenuItem.separatorItem];
    NSMenuItem *e = [m addItemWithTitle:@"Empty Trash\u2026" action:@selector(menuEmptyTrash:) keyEquivalent:@""]; e.target = self;
    e.enabled = trashFull();
    [self popUp:m at:t]; return;
  }
  if ([t.kind isEqualToString:@"folder"]) {
    NSMenuItem *o = [m addItemWithTitle:@"Open" action:@selector(menuOpen:) keyEquivalent:@""]; o.target = self; o.representedObject = t;
    NSMenuItem *r = [m addItemWithTitle:@"Show in Finder" action:@selector(menuReveal:) keyEquivalent:@""]; r.target = self; r.representedObject = t;
    [self popUp:m at:t]; return;
  }
  NSRunningApplication *app = [self appFor:t];
  NSMenuItem *opt = [[NSMenuItem alloc] initWithTitle:@"Options" action:nil keyEquivalent:@""];
  NSMenu *sub = [[NSMenu alloc] initWithTitle:@"Options"];
  NSMenuItem *show = [sub addItemWithTitle:@"Show in Finder" action:@selector(menuReveal:) keyEquivalent:@""];
  show.target = self; show.representedObject = t;
  opt.submenu = sub;
  if (!app) {
    NSMenuItem *o = [m addItemWithTitle:@"Open" action:@selector(menuOpen:) keyEquivalent:@""];
    o.target = self; o.representedObject = t;
    [m addItem:opt];
  } else {
    [m addItem:opt];
    [m addItem:NSMenuItem.separatorItem];
    NSMenuItem *h = [m addItemWithTitle:app.hidden ? @"Show" : @"Hide" action:@selector(menuHide:) keyEquivalent:@""];
    h.target = self; h.representedObject = app;
    if (![t.bid isEqualToString:@"com.apple.finder"]) {
      NSMenuItem *q = [m addItemWithTitle:@"Quit" action:@selector(menuQuit:) keyEquivalent:@""];
      q.target = self; q.representedObject = app;
      NSMenuItem *f = [m addItemWithTitle:@"Force Quit" action:@selector(menuForce:) keyEquivalent:@""];
      f.target = self; f.representedObject = app; f.alternate = YES; f.keyEquivalentModifierMask = NSEventModifierFlagOption;
    }
  }
  [self popUp:m at:t];
}
- (void)popUp:(NSMenu *)m at:(DTile *)t {
  [[Label shared] hide];
  self.menuShown = YES;
  NSPoint at = NSMakePoint(NSMinX(t.iconRect), NSMaxY(t.iconRect) + kMenuGap + m.size.height);
  [m popUpMenuPositioningItem:nil atLocation:at inView:self];
  self.menuShown = NO;
}
// Same question Finder asks, then Finder empties the Trash (macOS asks once to let DockBar control Finder).
- (void)menuEmptyTrash:(NSMenuItem *)i {
  NSAlert *a = [NSAlert new];
  a.messageText = @"Are you sure you want to permanently erase the items in the Trash?";
  a.informativeText = @"You can\u2019t undo this action.";
  [a addButtonWithTitle:@"Empty Trash"]; [a addButtonWithTitle:@"Cancel"];
  [NSApp activateIgnoringOtherApps:YES];
  if ([a runModal] != NSAlertFirstButtonReturn) return;
  NSAppleScript *s = [[NSAppleScript alloc] initWithSource:@"tell application \"Finder\" to empty trash"];
  NSDictionary *err = nil; [s executeAndReturnError:&err];
  if (err) NSLog(@"DockBar empty trash: %@", err);
  [self refreshTrash];
}
- (void)menuOpen:(NSMenuItem *)i { [self open:i.representedObject]; }
- (void)menuReveal:(NSMenuItem *)i { DTile *t = i.representedObject; if (t.url) [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[t.url]]; }
// These act only on the exact app the menu was opened for, and do nothing if it has quit in the meantime.
- (void)menuHide:(NSMenuItem *)i { NSRunningApplication *a = i.representedObject; if (!inDock(a)) return; if (a.hidden) [a unhide]; else [a hide]; }
- (void)menuQuit:(NSMenuItem *)i { NSRunningApplication *a = i.representedObject; if (inDock(a)) [a terminate]; }
- (void)menuForce:(NSMenuItem *)i { NSRunningApplication *a = i.representedObject; if (inDock(a)) [a forceTerminate]; }
@end

// ---------- one bar window per screen ----------
@interface Bar : NSPanel <FitsWindow>
@property (strong) BarView *view; @property CGDirectDisplayID display; @property BOOL covered;
@property (strong) NSScreen *scr;
- (void)setCovered:(BOOL)c animated:(BOOL)anim;
- (void)show:(NSArray<NSDictionary *> *)items onScreen:(NSScreen *)scr;
- (void)fitWindow;
@end
@implementation Bar
- (instancetype)init {
  self = [super initWithContentRect:NSMakeRect(0, 0, 200, 64)
                          styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                            backing:NSBackingStoreBuffered defer:NO];
  self.level = CGWindowLevelForKey(kCGDockWindowLevelKey);
  // Every desktop, never a full-screen app's space: that keeps it off full-screen apps and movies.
  self.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary |
                            NSWindowCollectionBehaviorIgnoresCycle;
  self.opaque = NO; self.backgroundColor = NSColor.clearColor; self.hasShadow = NO;
  self.hidesOnDeactivate = NO; self.becomesKeyOnlyIfNeeded = YES; self.releasedWhenClosed = NO;
  self.acceptsMouseMovedEvents = YES;
  self.view = [[BarView alloc] initWithFrame:self.contentView.bounds];
  self.view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  self.contentView = self.view;
  return self;
}
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
// Fades out while a maximised or full-screen window (a VM, a zoomed app...) fills this screen to the bottom.
- (void)setCovered:(BOOL)c animated:(BOOL)anim {
  if (c == self.covered && anim) return;
  self.covered = c; self.ignoresMouseEvents = c;
  if (c) [[Label shared] hide];
  if (anim) [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) { ctx.duration = 0.18; self.animator.alphaValue = c ? 0 : 1; }
                               completionHandler:nil];
  else self.alphaValue = c ? 0 : 1;
}
// Window: centred at the bottom of the screen, as wide and tall as the bar can get (the rest is transparent).
- (void)fitWindow {
  NSRect f = self.scr.frame;
  CGFloat w = MIN([self.view neededWidth], f.size.width), h = [self.view neededHeight];
  NSRect r = NSMakeRect(round(NSMidX(f) - w / 2), f.origin.y, round(w), ceil(h));
  if (!NSEqualRects(r, self.frame)) [self setFrame:r display:NO];
}
- (void)show:(NSArray<NSDictionary *> *)items onScreen:(NSScreen *)scr {
  BOOL first = self.scr == nil;
  self.scr = scr;
  self.display = [scr.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
  [self.view setItems:items animated:!first];
  [self fitWindow];
  [self.view layoutTiles];
  [self setCovered:self.covered animated:NO];
  [self orderFrontRegardless];
}
@end

// ---------- the app ----------
@interface App : NSObject <NSApplicationDelegate>
@property (strong) NSMutableArray<Bar *> *bars;
@property (copy) NSString *sig; @property (strong) NSDate *dockPrefsDate;
@property (strong) NSTimer *watchdog, *axPoll, *coverPoll, *ticker;
@property (strong) dispatch_source_t trashWatch;
@property (strong) NSMutableSet<NSRunningApplication *> *launching;
@property (strong) dispatch_source_t dockWatch;
@property (strong) NSMutableSet<NSRunningApplication *> *watched; @property BOOL rebuildQueued;
@end
static void *kRunCtx = &kRunCtx;
static void *kFinCtx = &kFinCtx;
static void *kPolCtx = &kPolCtx;
@implementation App
// The real Dock's order: pinned apps, other open apps, | recent apps (if on), | folders and stacks, Trash.
static NSArray *dockArray(CFStringRef key) {
  NSArray *a = CFBridgingRelease(CFPreferencesCopyAppValue(key, CFSTR("com.apple.dock")));
  return [a isKindOfClass:NSArray.class] ? a : @[];
}
static BOOL tileURL(NSDictionary *e, NSURL **url, NSString **bid, NSString **label) {
  if (![e isKindOfClass:NSDictionary.class]) return NO;
  NSDictionary *td = e[@"tile-data"]; if (![td isKindOfClass:NSDictionary.class]) return NO;
  NSDictionary *fd = td[@"file-data"]; NSString *s = fd[@"_CFURLString"];
  if (![s isKindOfClass:NSString.class]) return NO;
  NSURL *u = [fd[@"_CFURLStringType"] intValue] == 0 ? [NSURL fileURLWithPath:s] : [NSURL URLWithString:s];
  if (!u.isFileURL || ![[NSFileManager defaultManager] fileExistsAtPath:u.path]) return NO;
  *url = u; *bid = td[@"bundle-identifier"]; *label = td[@"file-label"];
  return YES;
}
- (NSArray<NSDictionary *> *)items {
  NSMutableArray *out = [NSMutableArray array]; NSMutableSet *seen = [NSMutableSet set];
  void (^addKind)(NSURL *, NSString *, NSString *, NSString *) = ^(NSURL *u, NSString *bid, NSString *name, NSString *kind) {
    NSString *key = u.path.stringByStandardizingPath;
    if (!u || !key || [seen containsObject:key]) return;
    [seen addObject:key];
    BOOL run = NO;
    if ([kind isEqualToString:@"app"] && bid.length)
      for (NSRunningApplication *a in [NSRunningApplication runningApplicationsWithBundleIdentifier:bid])
        if (a.finishedLaunching && inDock(a)) run = YES;
    NSString *nm = name ?: ([kind isEqualToString:@"app"] ? u.lastPathComponent.stringByDeletingPathExtension : u.lastPathComponent);
    [out addObject:@{ @"url": u, @"bid": bid ?: @"", @"name": nm, @"running": @(run), @"kind": kind }];
  };
  void (^add)(NSURL *, NSString *, NSString *) = ^(NSURL *u, NSString *bid, NSString *name) { addKind(u, bid, name, @"app"); };
  NSURL *finder = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:@"com.apple.finder"];
  add(finder ?: [NSURL fileURLWithPath:@"/System/Library/CoreServices/Finder.app"], @"com.apple.finder", @"Finder");
  // Apps pinned in the real Dock, in the same order.
  CFPreferencesAppSynchronize(CFSTR("com.apple.dock"));
  for (NSDictionary *e in dockArray(CFSTR("persistent-apps"))) {
    NSURL *u; NSString *b, *l; if (tileURL(e, &u, &b, &l)) add(u, b, l);
  }
  // Other open apps (the kind that show in the Dock), right after the pinned ones, before the divider.
  NSMutableArray *extra = [NSMutableArray array];
  for (NSRunningApplication *a in NSWorkspace.sharedWorkspace.runningApplications) {
    if (!inDock(a) || !a.bundleURL) continue;   // a quit app goes at once
    if ([seen containsObject:a.bundleURL.path.stringByStandardizingPath]) continue;
    if ([a.bundleIdentifier isEqualToString:NSBundle.mainBundle.bundleIdentifier]) continue;
    [extra addObject:a];
  }
  for (NSRunningApplication *a in extra) add(a.bundleURL, a.bundleIdentifier, a.localizedName);
  [out addObject:@{ @"sep": @YES, @"key": @"|sep1|" }];
  // Recent apps, in their own section, only if "Show suggested and recent apps in Dock" is on.
  NSUserDefaults *dock = [[NSUserDefaults alloc] initWithSuiteName:@"com.apple.dock"];
  BOOL recents = [dock objectForKey:@"show-recents"] ? [dock boolForKey:@"show-recents"] : YES;
  if (recents) {
    NSUInteger before = out.count;
    for (NSDictionary *e in dockArray(CFSTR("recent-apps"))) {
      NSURL *u; NSString *b, *l; if (tileURL(e, &u, &b, &l)) add(u, b, l);
    }
    if (out.count > before) [out addObject:@{ @"sep": @YES, @"key": @"|sep2|" }];
  }
  // Folders and stacks (Downloads...), then the Trash, always last.
  for (NSDictionary *e in dockArray(CFSTR("persistent-others"))) {
    NSURL *u; NSString *b, *l; if (tileURL(e, &u, &b, &l)) addKind(u, nil, l, @"folder");
  }
  NSURL *trash = [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@".Trash"] isDirectory:YES];
  [out addObject:@{ @"url": trash, @"bid": @"", @"name": @"Trash", @"running": @NO, @"kind": @"trash", @"key": @"|trash|" }];
  return out;
}
static BOOL isMain(NSScreen *s) {
  NSNumber *n = s.deviceDescription[@"NSScreenNumber"];
  return n && n.unsignedIntValue == CGMainDisplayID();
}
static BOOL dockOn(NSScreen *s) {   // the real Dock keeps space free on the screen it sits on
  NSRect f = s.frame, v = s.visibleFrame;
  return v.origin.y > f.origin.y || v.origin.x > f.origin.x || NSMaxX(v) < NSMaxX(f);
}
// Every screen except the main one (where the real Dock lives), and never where the real Dock sits right now.
- (NSArray<NSScreen *> *)targetScreens {
  NSMutableArray *out = [NSMutableArray array];
  for (NSScreen *s in NSScreen.screens) if (!isMain(s) && !dockOn(s)) [out addObject:s];
  return out;
}
- (NSString *)signature {
  NSMutableString *m = [NSMutableString string];
  for (NSScreen *s in NSScreen.screens) [m appendFormat:@"%@|%@;", NSStringFromRect(s.frame), NSStringFromRect(s.visibleFrame)];
  [m appendFormat:@"%d", NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceTransparency];
  return m;
}
// Testing only, off unless set:  defaults write local.dockbar DebugLog /path/to/file
- (void)debugLog:(NSArray *)items {
  NSString *p = [NSUserDefaults.standardUserDefaults stringForKey:@"DebugLog"]; if (!p.length) return;
  NSMutableArray *n = [NSMutableArray array];
  for (NSDictionary *d in items) if ([d[@"kind"] isEqual:@"app"]) [n addObject:[NSString stringWithFormat:@"%@%@", d[@"bid"], [d[@"running"] boolValue] ? @"*" : @""]];
  FILE *f = fopen(p.fileSystemRepresentation, "a"); if (!f) return;
  fprintf(f, "%.3f watched=%lu running=%lu %s\n", NSDate.date.timeIntervalSince1970, (unsigned long)self.watched.count,
          (unsigned long)NSWorkspace.sharedWorkspace.runningApplications.count, [n componentsJoinedByString:@" "].UTF8String);
  fclose(f);
}
- (void)rebuild {
  rebuildGeometry();
  if (gDisplays < 2) { [self quitNow]; return; }
  readDock();
  self.sig = [self signature];
  NSArray *screens = [self targetScreens], *items = [self items];
  while (self.bars.count < screens.count) [self.bars addObject:[Bar new]];
  while (self.bars.count > screens.count) { [self.bars.lastObject orderOut:nil]; [self.bars removeLastObject]; }
  for (NSUInteger i = 0; i < screens.count; i++) [self.bars[i] show:items onScreen:screens[i]];
  [self debugLog:items];
}
// Every 0.5 s: does a normal window fill a bar's screen down to the bottom edge? Then that bar fades out.
- (void)checkCovered {
  if (!self.bars.count) return;
  CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
  if (!list) return;
  pid_t me = getpid(); CFIndex n = CFArrayGetCount(list);
  for (Bar *b in self.bars) {
    CGRect d = CGDisplayBounds(b.display);
    BOOL covered = NO;
    for (CFIndex i = 0; i < n && !covered; i++) {
      NSDictionary *w = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
      if ([w[(__bridge id)kCGWindowLayer] intValue] != 0) continue;
      if ([w[(__bridge id)kCGWindowOwnerPID] intValue] == me) continue;
      NSNumber *alpha = w[(__bridge id)kCGWindowAlpha]; if (alpha && alpha.doubleValue <= 0.01) continue;
      CGRect wb;
      if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge id)kCGWindowBounds], &wb)) continue;
      CGRect hit = CGRectIntersection(wb, d);
      if (CGRectIsNull(hit)) continue;
      covered = hit.size.width >= d.size.width * 0.9 && hit.size.height >= d.size.height * 0.5 &&
                CGRectGetMaxY(hit) >= CGRectGetMaxY(d) - 4;
    }
    [b setCovered:covered animated:YES];
  }
  CFRelease(list);
}
- (NSDate *)dockDate {
  NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/com.apple.dock.plist"];
  return [[NSFileManager defaultManager] attributesOfItemAtPath:p error:nil].fileModificationDate;
}
// Every 3 s: did the real Dock's settings or the screens change?
- (void)tick {
  NSDate *d = [self dockDate];
  BOOL prefs = d && ![d isEqualToDate:self.dockPrefsDate];
  if (prefs) self.dockPrefsDate = d;
  if (prefs || ![[self signature] isEqualToString:self.sig]) [self rebuild];
}
// ----- the Dock lock, always on -----
- (void)lockOn:(BOOL)prompt {
  if (gTap) return;
  BOOL trusted = prompt ? AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES })
                        : AXIsProcessTrusted();
  if (trusted && tapStart()) {
    [self.axPoll invalidate]; self.axPoll = nil;
    if (!self.watchdog) {
      self.watchdog = [NSTimer scheduledTimerWithTimeInterval:5 repeats:YES block:^(NSTimer *t) {
        if (gTap && !CGEventTapIsEnabled(gTap)) CGEventTapEnable(gTap, true);
      }];
      self.watchdog.tolerance = 2;
    }
    return;
  }
  if (!self.axPoll) {   // wait for the permission, then start without a relaunch
    __weak App *me = self;
    self.axPoll = [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *t) {
      if (AXIsProcessTrusted()) [me lockOn:NO];
    }];
  }
}
- (void)quitNow { tapStop(); [NSApp terminate:nil]; }
// Follows the real Dock the moment its settings file changes (an app kept in or removed from the Dock, a folder
// added...). macOS replaces that file rather than editing it, so the watch is set up again after each change.
- (void)armDockWatch {
  if (self.dockWatch) { dispatch_source_cancel(self.dockWatch); self.dockWatch = nil; }
  NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/com.apple.dock.plist"];
  int fd = open(p.fileSystemRepresentation, O_EVTONLY);
  if (fd < 0) return;
  dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, fd,
      DISPATCH_VNODE_WRITE | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_EXTEND, dispatch_get_main_queue());
  __weak App *me = self;
  dispatch_source_set_event_handler(src, ^{
    unsigned long flags = dispatch_source_get_data(src);
    App *s = me; if (!s) return;
    s.dockPrefsDate = [s dockDate];
    [s rebuild];
    if (flags & (DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME))   // file was swapped: watch the new one
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [me armDockWatch]; });
  });
  dispatch_source_set_cancel_handler(src, ^{ close(fd); });
  self.dockWatch = src;
  dispatch_resume(src);
}
// Any app starting to open (from the Dock, Spotlight, Finder...): its icon bounces here too until it has opened.
- (void)watchLaunch:(NSRunningApplication *)a {
  if (!a.bundleURL || [self.launching containsObject:a]) return;
  [self.launching addObject:a];
  [a addObserver:self forKeyPath:@"finishedLaunching" options:0 context:kFinCtx];
  [self rebuild];                                         // adds its icon (sliding in) if it isn't pinned
  if (gAnim) for (Bar *b in self.bars) [b.view bounceURL:a.bundleURL on:YES];
  if (a.finishedLaunching) [self launched:a];             // it may have finished before we started watching
}
// A quit app leaves the real Dock at once by turning into a background process, but that process can live on for
// a long time (WhatsApp: 23 s). So follow each app's kind, not only its end. Main thread only.
- (void)watchPolicy:(NSRunningApplication *)a {
  if (!self.watched || [self.watched containsObject:a]) return;
  [self.watched addObject:a];                             // also keeps it alive while it is observed
  [a addObserver:self forKeyPath:@"activationPolicy" options:0 context:kPolCtx];
}
- (void)unwatchPolicy:(NSRunningApplication *)a {
  NSRunningApplication *w = [self.watched member:a];      // the very object that was observed
  if (!w) return;
  [w removeObserver:self forKeyPath:@"activationPolicy" context:kPolCtx];
  [self.watched removeObject:w];
}
- (void)rebuildSoon {                                     // several changes at once: one rebuild
  if (self.rebuildQueued || !self.watched) return;
  self.rebuildQueued = YES;
  dispatch_async(dispatch_get_main_queue(), ^{ self.rebuildQueued = NO; if (self.watched) [self rebuild]; });
}
- (void)launched:(NSRunningApplication *)a {
  if (![self.launching containsObject:a]) return;
  [a removeObserver:self forKeyPath:@"finishedLaunching" context:kFinCtx];
  [self.launching removeObject:a];
  for (Bar *b in self.bars) [b.view bounceURL:a.bundleURL on:NO];
  [self rebuild];                                         // shows its dot
}
- (void)observeValueForKeyPath:(NSString *)kp ofObject:(id)obj change:(NSDictionary *)change context:(void *)ctx {
  if (ctx == kRunCtx) {
    if ([change[NSKeyValueChangeKindKey] integerValue] == NSKeyValueChangeRemoval) {   // an app quit: slide it out
      NSArray *gone = change[NSKeyValueChangeOldKey];
      gone = [gone isKindOfClass:NSArray.class] ? [gone copy] : @[];
      dispatch_async(dispatch_get_main_queue(), ^{
        for (NSRunningApplication *a in gone) [self unwatchPolicy:a];
        [self rebuild];
      });
      return;
    }
    NSArray *added = change[NSKeyValueChangeNewKey];
    if (![added isKindOfClass:NSArray.class]) return;
    NSArray *copy = [added copy];
    dispatch_async(dispatch_get_main_queue(), ^{
      for (NSRunningApplication *a in copy) [self watchPolicy:a];
      for (NSRunningApplication *a in copy)
        if (!a.finishedLaunching && a.activationPolicy != NSApplicationActivationPolicyProhibited) [self watchLaunch:a];
    });
  } else if (ctx == kPolCtx) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self rebuildSoon]; });
  } else if (ctx == kFinCtx) {
    NSRunningApplication *a = obj;
    if (a.finishedLaunching) dispatch_async(dispatch_get_main_queue(), ^{ [self launched:a]; });
  } else [super observeValueForKeyPath:kp ofObject:obj change:change context:ctx];
}
- (void)applicationWillTerminate:(NSNotification *)n {
  [self.watchdog invalidate]; [self.axPoll invalidate]; tapStop();
  for (NSRunningApplication *a in [self.launching copy]) [a removeObserver:self forKeyPath:@"finishedLaunching" context:kFinCtx];
  [self.launching removeAllObjects];
  for (NSRunningApplication *a in [self.watched copy]) [self unwatchPolicy:a];
  self.watched = nil;
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
  rebuildGeometry();
  if (gDisplays < 2) { [self quitNow]; return; }        // started with one screen: nothing to do
  CGDisplayRegisterReconfigurationCallback(displaysChanged, NULL);
  [self lockOn:YES];
  self.bars = [NSMutableArray array]; self.dockPrefsDate = [self dockDate];
  self.launching = [NSMutableSet set]; self.watched = [NSMutableSet set];
  [NSWorkspace.sharedWorkspace addObserver:self forKeyPath:@"runningApplications"
                                   options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld context:kRunCtx];
  for (NSRunningApplication *a in NSWorkspace.sharedWorkspace.runningApplications) [self watchPolicy:a];
  [self armDockWatch];
  NSNotificationCenter *ws = NSWorkspace.sharedWorkspace.notificationCenter;
  for (NSString *name in @[NSWorkspaceDidLaunchApplicationNotification, NSWorkspaceDidTerminateApplicationNotification,
                           NSWorkspaceActiveSpaceDidChangeNotification, NSWorkspaceDidWakeNotification,
                           NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification])
    [ws addObserver:self selector:@selector(rebuild) name:name object:nil];
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(rebuild)
                                             name:NSApplicationDidChangeScreenParametersNotification object:nil];
  [NSDistributedNotificationCenter.defaultCenter addObserver:self selector:@selector(rebuild)
                                                        name:@"com.apple.dock.prefchanged" object:nil];
  self.coverPoll = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(checkCovered) userInfo:nil repeats:YES];
  self.coverPoll.tolerance = 0.2;
  self.ticker = [NSTimer scheduledTimerWithTimeInterval:3 target:self selector:@selector(tick) userInfo:nil repeats:YES];
  self.ticker.tolerance = 1.5;
  // The Trash icon changes between empty and full when ~/.Trash changes (no polling). If macOS refuses to let
  // DockBar watch the folder, the icon still updates after opening or emptying the Trash from the bar.
  int fd = open([[NSHomeDirectory() stringByAppendingPathComponent:@".Trash"] fileSystemRepresentation], O_EVTONLY);
  if (fd >= 0) {
    self.trashWatch = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, fd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_EXTEND | DISPATCH_VNODE_LINK, dispatch_get_main_queue());
    __weak App *me = self;
    dispatch_source_set_event_handler(self.trashWatch, ^{ for (Bar *b in me.bars) [b.view refreshTrash]; });
    dispatch_source_set_cancel_handler(self.trashWatch, ^{ close(fd); });
    dispatch_resume(self.trashWatch);
  }
  [self rebuild];
}
@end

int main(void) {
  @autoreleasepool {
    NSApplication *app = NSApplication.sharedApplication;
    app.activationPolicy = NSApplicationActivationPolicyAccessory;
    App *d = [App new]; app.delegate = d;
    [app run];
  }
  return 0;
}
