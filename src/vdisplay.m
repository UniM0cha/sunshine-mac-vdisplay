/*
 * sunshine-mac-vdisplay — on-demand virtual display for the official Sunshine on macOS.
 *
 * Copyright (C) 2026 UniM0cha
 *
 * This program is free software: you can redistribute it and/or modify it under
 * the terms of the GNU General Public License as published by the Free Software
 * Foundation, version 3.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT
 * ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
 * FOR A PARTICULAR PURPOSE. See the GNU General Public License for more details.
 *
 * The private-API declarations (CGVirtualDisplay*, SLS*DisplayConfiguration) and
 * the create -> enable -> un-mirror -> pick-mode sequence are adapted from Lumen
 * (https://github.com/lumaaaaaa/Lumen, GPL-3.0, a fork of LizardByte/Sunshine),
 * files src/platform/macos/vd_helper.m and virtual_display.m at commit 5c3bd0f.
 * See NOTICE.md.
 *
 * Commands:
 *   vdisplay daemon          (run by the launch agent) owns the virtual display for its whole life
 *   vdisplay up              start a session: re-mode the display, make it main, hide physical displays
 *   vdisplay wait            block until the session ends (used as the Sunshine app command)
 *   vdisplay down            end the session and park the display again
 *   vdisplay status | list   print daemon state / online displays
 *   vdisplay restore         emergency: bring physical displays back
 *   vdisplay stop            stop the daemon (removes the virtual display)
 *   vdisplay install-agent | uninstall-agent
 */
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <libproc.h>
#include <signal.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

// ---- Private API (macOS 14+), see header comment for origin -----------------

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) unsigned int hiDPI;
@property (retain, nonatomic) NSArray *modes;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) CGPoint whitePoint;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (copy, nonatomic) void (^terminationHandler)(id, id);
- (void)setDispatchQueue:(dispatch_queue_t)queue;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) unsigned int displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

extern CGError SLSBeginDisplayConfiguration(CGDisplayConfigRef *);
extern CGError SLSConfigureDisplayEnabled(CGDisplayConfigRef, CGDirectDisplayID, bool);
extern CGError SLSCompleteDisplayConfiguration(CGDisplayConfigRef, CGConfigureOption, uint32_t);

// ---- Constants ---------------------------------------------------------------

static const unsigned int kVendorID = 0x5356;  // "SV"
static const unsigned int kProductID = 0x4450;  // "DP"
static const unsigned int kSerial = 0x20261225;

typedef NS_ENUM(int, PrivacyMode) {
  PrivacyNone = 0,  // virtual display becomes main, physical displays stay extended
  PrivacyBlack,  // physical displays mirror the virtual one and get an all-black gamma table
  PrivacyDisable,  // physical displays are disabled in WindowServer (private API)
};

// ---- Paths, logging, state ---------------------------------------------------

static NSString *stateDir(void) {
  NSString *d = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/sunshine-vdisplay"];
  [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
  return d;
}
static NSString *statePath(void) {
  return [stateDir() stringByAppendingPathComponent:@"state.json"];
}
static NSString *physicalPath(void) {
  return [stateDir() stringByAppendingPathComponent:@"physical.json"];
}
static NSString *logPath(void) {
  return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/sunshine-vdisplay.log"];
}

static void logmsg(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void logmsg(NSString *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
  va_end(ap);
  NSDateFormatter *df = [[NSDateFormatter alloc] init];
  df.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
  NSString *line = [NSString stringWithFormat:@"[%@] [%d] %@\n", [df stringFromDate:[NSDate date]], getpid(), msg];
  fputs(line.UTF8String, stderr);
  FILE *f = fopen(logPath().fileSystemRepresentation, "a");
  if (f) {
    fputs(line.UTF8String, f);
    fclose(f);
  }
}

static NSDictionary *readJSON(NSString *path) {
  NSData *d = [NSData dataWithContentsOfFile:path];
  if (!d) return nil;
  id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
  return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}
static void writeJSON(NSString *path, NSDictionary *obj) {
  NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
  [d writeToFile:path atomically:YES];
}

static BOOL pidAlive(pid_t pid) {
  if (pid <= 1) return NO;
  waitpid(pid, NULL, WNOHANG);  // reap it if it is our own child, so a zombie does not count as alive
  return kill(pid, 0) == 0 || errno == EPERM;
}

// ---- Display helpers ---------------------------------------------------------

static BOOL isOurVirtual(CGDirectDisplayID d) {
  return CGDisplayVendorNumber(d) == kVendorID && CGDisplayModelNumber(d) == kProductID;
}

static NSArray<NSNumber *> *onlineDisplays(void) {
  CGDirectDisplayID ids[32];
  uint32_t n = 0;
  CGGetOnlineDisplayList(32, ids, &n);
  NSMutableArray *a = [NSMutableArray array];
  for (uint32_t i = 0; i < n; i++) [a addObject:@(ids[i])];
  return a;
}

static NSString *describeDisplay(CGDirectDisplayID d) {
  CGDisplayModeRef m = CGDisplayCopyDisplayMode(d);
  CGRect b = CGDisplayBounds(d);
  NSString *s = [NSString stringWithFormat:@"id=%u%@%@%@ active=%d mirrors=%u origin=(%.0f,%.0f) logical=%zux%zu pixel=%zux%zu %.0fHz",
                                           d, CGDisplayIsMain(d) ? @" MAIN" : @"", CGDisplayIsBuiltin(d) ? @" builtin" : @"",
                                           isOurVirtual(d) ? @" virtual(ours)" : @"", CGDisplayIsActive(d), CGDisplayMirrorsDisplay(d),
                                           b.origin.x, b.origin.y, m ? CGDisplayModeGetWidth(m) : 0, m ? CGDisplayModeGetHeight(m) : 0,
                                           m ? CGDisplayModeGetPixelWidth(m) : 0, m ? CGDisplayModeGetPixelHeight(m) : 0,
                                           m ? CGDisplayModeGetRefreshRate(m) : 0.0];
  if (m) CGDisplayModeRelease(m);
  return s;
}

static void logDisplays(NSString *title) {
  logmsg(@"%@", title);
  for (NSNumber *n in onlineDisplays()) logmsg(@"    %@", describeDisplay(n.unsignedIntValue));
}

static BOOL gammaIsBlack(CGDirectDisplayID d) {
  CGGammaValue r[256], g[256], b[256];
  uint32_t n = 0;
  if (CGGetDisplayTransferByTable(d, 256, r, g, b, &n) != kCGErrorSuccess || n == 0) return NO;
  return r[n - 1] < 0.01 && g[n - 1] < 0.01 && b[n - 1] < 0.01;
}

static void setGammaBlack(CGDirectDisplayID d) {
  CGGammaValue z[2] = {0, 0};
  CGSetDisplayTransferByTable(d, 2, z, z, z);
}

static BOOL lidClosed(void) {
  io_registry_entry_t root = IORegistryEntryFromPath(kIOMainPortDefault, "IOService:/IOResources/IOPowerManagement");
  if (!root) root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
  if (!root) return NO;
  CFTypeRef v = IORegistryEntryCreateCFProperty(root, CFSTR("AppleClamshellState"), kCFAllocatorDefault, 0);
  IOObjectRelease(root);
  BOOL closed = v && CFGetTypeID(v) == CFBooleanGetTypeID() && CFBooleanGetValue(v);
  if (v) CFRelease(v);
  return closed;
}

static void wakeDisplays(void) {
  IOPMAssertionID a = 0;
  IOPMAssertionDeclareUserActivity(CFSTR("sunshine-vdisplay"), kIOPMUserActiveLocal, &a);
}

static pid_t spawnDetached(NSArray<NSString *> *args) {
  char exe[4096];
  uint32_t size = sizeof(exe);
  extern int _NSGetExecutablePath(char *, uint32_t *);
  if (_NSGetExecutablePath(exe, &size) != 0) return 0;
  char **argv = calloc(args.count + 2, sizeof(char *));
  argv[0] = exe;
  for (NSUInteger i = 0; i < args.count; i++) argv[i + 1] = strdup(args[i].UTF8String);
  posix_spawn_file_actions_t fa;
  posix_spawn_file_actions_init(&fa);
  posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
  posix_spawn_file_actions_addopen(&fa, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
  posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
  posix_spawnattr_t attr;
  posix_spawnattr_init(&attr);
  posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);
  pid_t pid = 0;
  int err = posix_spawn(&pid, exe, &fa, &attr, argv, environ);
  if (err != 0) {
    logmsg(@"cannot spawn %@: %s", args.firstObject, strerror(err));
    return 0;
  }
  return pid;
}

// ---- Sunshine process helpers ------------------------------------------------

// Sunshine processes (pid -> start time). Sunshine re-launches itself as a child
// on "restart", so there can be several.
static NSDictionary<NSNumber *, NSNumber *> *sunshineProcesses(NSString **bundleOut) {
  NSMutableDictionary *r = [NSMutableDictionary dictionary];
  int n = proc_listallpids(NULL, 0);
  if (n <= 0) return r;
  pid_t *pids = calloc(n + 64, sizeof(pid_t));
  n = proc_listallpids(pids, (n + 64) * (int) sizeof(pid_t));
  for (int i = 0; i < n; i++) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(pids[i], path, sizeof(path)) <= 0) continue;
    NSString *p = @(path);
    if (![p hasSuffix:@"/Sunshine.app/Contents/MacOS/Sunshine"]) continue;
    struct proc_bsdinfo info;
    if (proc_pidinfo(pids[i], PROC_PIDTBSDINFO, 0, &info, sizeof(info)) <= 0) continue;
    if (info.pbi_uid != getuid()) continue;
    r[@(pids[i])] = @((double) info.pbi_start_tvsec + info.pbi_start_tvusec / 1e6);
    if (bundleOut) *bundleOut = [p substringToIndex:p.length - @"/Contents/MacOS/Sunshine".length];
  }
  free(pids);
  return r;
}

// The one place that decides what a Sunshine log line means. Only a whole line
// in Sunshine's own format counts: "[date time.ms]: Info: CLIENT CONNECTED".
// Text that merely contains those words (for example a client-supplied name
// echoed into another log line) is ignored. Returns +1, -1 or 0.
static int sunshineLineEvent(NSString *line) {
  static NSRegularExpression *re;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    re = [NSRegularExpression regularExpressionWithPattern:@"^\\[\\d{4}-\\d{2}-\\d{2} \\d{2}:\\d{2}:\\d{2}\\.\\d{3}\\]: Info: CLIENT (CONNECTED|DISCONNECTED)\\r?$" options:0 error:nil];
  });
  NSTextCheckingResult *m = [re firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
  if (!m) return 0;
  return [[line substringWithRange:[m rangeAtIndex:1]] isEqual:@"CONNECTED"] ? 1 : -1;
}

// YES only when the log can be read and shows no connected client. Anything
// unreadable counts as "busy", so Sunshine is never restarted on a guess.
static BOOL sunshineIdle(NSString *logFile) {
  NSData *data = [NSData dataWithContentsOfFile:logFile];
  if (!data) return NO;
  NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
  if (!text) return NO;
  int sessions = 0;
  for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
    int ev = sunshineLineEvent(line);
    if (ev > 0) sessions++;
    else if (ev < 0 && sessions > 0) sessions--;
  }
  return sessions == 0;
}

static long processStart(pid_t pid) {
  struct proc_bsdinfo info;
  if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) <= 0) return 0;
  return (long) info.pbi_start_tvsec;
}

static NSString *selfPath(void) {
  char exe[4096];
  uint32_t size = sizeof(exe);
  extern int _NSGetExecutablePath(char *, uint32_t *);
  return _NSGetExecutablePath(exe, &size) == 0 ? @(exe) : @"vdisplay";
}

static int runTool(NSString *tool, NSArray *args) {
  NSTask *t = [[NSTask alloc] init];
  t.executableURL = [NSURL fileURLWithPath:tool];
  t.arguments = args;
  t.standardOutput = [NSFileHandle fileHandleWithNullDevice];
  t.standardError = [NSFileHandle fileHandleWithNullDevice];
  if (![t launchAndReturnError:nil]) return -1;
  [t waitUntilExit];
  return t.terminationStatus;
}

// ---- Daemon ------------------------------------------------------------------
//
// The daemon owns one virtual display for its whole life. A process that has
// already started an AVCaptureScreenInput (Sunshine does at startup) never gets
// frames from a display created later, so the display must exist before Sunshine
// starts. While idle it is "parked" as a mirror of the physical display; a
// session re-modes it, makes it the main display and hides the physical ones.

static CGVirtualDisplay *gDisplay;
static CGVirtualDisplayDescriptor *gDescriptor;
static CGDirectDisplayID gVirtualID;
static double gCreated;  // epoch seconds when the display came online
static BOOL gActive;
static PrivacyMode gPrivacy = PrivacyBlack;
static NSMutableArray<NSNumber *> *gPhysical;
static NSMutableDictionary<NSNumber *, NSValue *> *gOrigins;
static BOOL gReapplyScheduled;
static dispatch_source_t gVerifyTimer, gWatchTimer;
static IOPMAssertionID gNoDisplaySleep, gNoSystemSleep;
static NSString *gSunshineLog;
static NSMutableDictionary *gState;

static void publishState(void) {
  gState[@"pid"] = @(getpid());
  gState[@"pid_start"] = @(processStart(getpid()));
  gState[@"display_id"] = @(gVirtualID);
  gState[@"created"] = @(gCreated);
  gState[@"active"] = @(gActive);
  writeJSON(statePath(), gState);
}

static NSArray<NSNumber *> *currentPhysical(void) {
  NSMutableArray *a = [NSMutableArray array];
  for (NSNumber *n in onlineDisplays()) {
    if (n.unsignedIntValue != gVirtualID && !isOurVirtual(n.unsignedIntValue)) [a addObject:n];
  }
  return a;
}

static void rememberPhysical(void) {
  for (NSNumber *n in currentPhysical()) {
    if (![gPhysical containsObject:n]) [gPhysical addObject:n];
  }
  writeJSON(physicalPath(), @{@"physical": gPhysical});
}

static BOOL applySettings(int width, int height, int fps, int scale) {
  CGVirtualDisplaySettings *settings = [[CGVirtualDisplaySettings alloc] init];
  CGVirtualDisplayMode *full = [[CGVirtualDisplayMode alloc] initWithWidth:width height:height refreshRate:fps];
  if (scale == 2) {
    CGVirtualDisplayMode *half = [[CGVirtualDisplayMode alloc] initWithWidth:width / 2 height:height / 2 refreshRate:fps];
    settings.hiDPI = 1;
    settings.modes = @[full, half];
  } else {
    settings.hiDPI = 0;
    settings.modes = @[full];
  }
  BOOL ok = [gDisplay applySettings:settings];
  logmsg(@"applySettings %dx%d@%d scale=%d -> %d (display id=%u)", width, height, fps, scale, ok, gDisplay.displayID);
  return ok;
}

static BOOL selectMode(CGDirectDisplayID d, int logicalW, int logicalH, int pixelW, int fps) {
  NSDictionary *opts = @{(__bridge NSString *) kCGDisplayShowDuplicateLowResolutionModes: @YES};
  CFArrayRef modes = CGDisplayCopyAllDisplayModes(d, (__bridge CFDictionaryRef) opts);
  if (!modes) return NO;
  CGDisplayModeRef best = NULL;
  for (CFIndex i = 0; i < CFArrayGetCount(modes); i++) {
    CGDisplayModeRef m = (CGDisplayModeRef) CFArrayGetValueAtIndex(modes, i);
    if ((int) CGDisplayModeGetWidth(m) == logicalW && (int) CGDisplayModeGetHeight(m) == logicalH &&
        (int) CGDisplayModeGetPixelWidth(m) == pixelW) {
      if (!best || fabs(CGDisplayModeGetRefreshRate(m) - fps) < fabs(CGDisplayModeGetRefreshRate(best) - fps)) best = m;
    }
  }
  BOOL ok = NO;
  if (best) {
    CGDisplayConfigRef c = NULL;
    CGError e = CGBeginDisplayConfiguration(&c);
    if (e == kCGErrorSuccess) {
      CGConfigureDisplayWithDisplayMode(c, d, best, NULL);
      e = CGCompleteDisplayConfiguration(c, kCGConfigureForSession);
    }
    logmsg(@"set mode logical=%dx%d pixelW=%d -> %d", logicalW, logicalH, pixelW, e);
    ok = (e == kCGErrorSuccess);
  } else {
  }
  CFRelease(modes);
  return ok;
}

// Session layout: the virtual display is the main display, physical displays
// are hidden according to gPrivacy. Safe to call repeatedly.
static void applyLayout(void) {
  rememberPhysical();
  CGDisplayConfigRef c = NULL;

  if (gPrivacy == PrivacyDisable) {
    if (SLSBeginDisplayConfiguration(&c) == kCGErrorSuccess && c) {
      CGConfigureDisplayMirrorOfDisplay(c, gVirtualID, kCGNullDirectDisplay);
      CGConfigureDisplayOrigin(c, gVirtualID, 0, 0);
      for (NSNumber *n in gPhysical) SLSConfigureDisplayEnabled(c, n.unsignedIntValue, false);
      CGError e = SLSCompleteDisplayConfiguration(c, kCGConfigureForAppOnly, 0);
      logmsg(@"layout(disable) -> %d", e);
    }
    return;
  }

  if (CGBeginDisplayConfiguration(&c) != kCGErrorSuccess || !c) {
    logmsg(@"CGBeginDisplayConfiguration failed");
    return;
  }
  CGConfigureDisplayMirrorOfDisplay(c, gVirtualID, kCGNullDirectDisplay);
  CGConfigureDisplayOrigin(c, gVirtualID, 0, 0);
  int32_t x = (int32_t) CGDisplayPixelsWide(gVirtualID);
  for (NSNumber *n in currentPhysical()) {
    CGDirectDisplayID d = n.unsignedIntValue;
    if (gPrivacy == PrivacyBlack) {
      CGConfigureDisplayMirrorOfDisplay(c, d, gVirtualID);
    } else {
      CGConfigureDisplayMirrorOfDisplay(c, d, kCGNullDirectDisplay);
      CGConfigureDisplayOrigin(c, d, x, 0);
      x += (int32_t) CGDisplayPixelsWide(d);
    }
  }
  CGError e = CGCompleteDisplayConfiguration(c, kCGConfigureForAppOnly);
  logmsg(@"layout(%@) -> %d", gPrivacy == PrivacyBlack ? @"black" : @"none", e);
  if (gPrivacy == PrivacyBlack) {
    for (NSNumber *n in currentPhysical()) setGammaBlack(n.unsignedIntValue);
  }
}

// True only when the physical displays are really hidden the way gPrivacy asks.
static BOOL privacyVerified(void) {
  if (CGMainDisplayID() != gVirtualID) return NO;
  if (gPrivacy == PrivacyNone) return YES;
  for (NSNumber *n in currentPhysical()) {
    CGDirectDisplayID d = n.unsignedIntValue;
    if (gPrivacy == PrivacyDisable) return NO;  // a physical display is still online
    if (CGDisplayMirrorsDisplay(d) != gVirtualID || !gammaIsBlack(d)) return NO;
  }
  return YES;
}

// Idle layout: physical displays as they were, the virtual display tucked away
// as a mirror of the main physical display.
static void parkLayout(void) {
  CGDisplayConfigRef c = NULL;
  if (SLSBeginDisplayConfiguration(&c) == kCGErrorSuccess && c) {
    BOOL any = NO;
    NSArray *online = onlineDisplays();
    NSArray *saved = readJSON(physicalPath())[@"physical"];
    for (NSNumber *n in ([saved isKindOfClass:[NSArray class]] ? saved : @[])) {
      if ([online containsObject:n]) continue;
      SLSConfigureDisplayEnabled(c, n.unsignedIntValue, true);
      any = YES;
    }
    if (any) {
      CGError e = SLSCompleteDisplayConfiguration(c, kCGConfigureForSession, 0);
      logmsg(@"re-enabled disabled physical displays -> %d", e);
      sleep(2);
    } else {
      CGCancelDisplayConfiguration(c);
    }
  }

  NSArray<NSNumber *> *phys = currentPhysical();
  if (CGBeginDisplayConfiguration(&c) == kCGErrorSuccess && c) {
    for (NSNumber *n in phys) {
      CGConfigureDisplayMirrorOfDisplay(c, n.unsignedIntValue, kCGNullDirectDisplay);
      NSValue *o = gOrigins[n];
      if (o) CGConfigureDisplayOrigin(c, n.unsignedIntValue, (int32_t) o.pointValue.x, (int32_t) o.pointValue.y);
    }
    CGError e = CGCompleteDisplayConfiguration(c, kCGConfigureForAppOnly);
    logmsg(@"un-mirror physical -> %d", e);
  }
  CGDisplayRestoreColorSyncSettings();
  usleep(300000);
  phys = currentPhysical();
  if (phys.count) {
    CGDirectDisplayID home = CGMainDisplayID();
    if (home == gVirtualID || isOurVirtual(home)) home = phys.firstObject.unsignedIntValue;
    // Joining a mirror set can make macOS pick another scaled mode for the
    // physical display; keep the one the user had.
    CGDisplayModeRef before = CGDisplayCopyDisplayMode(home);
    if (CGBeginDisplayConfiguration(&c) == kCGErrorSuccess && c) {
      CGConfigureDisplayMirrorOfDisplay(c, gVirtualID, home);
      if (before) CGConfigureDisplayWithDisplayMode(c, home, before, NULL);
      CGError e = CGCompleteDisplayConfiguration(c, kCGConfigureForAppOnly);
      logmsg(@"park: virtual mirrors %u -> %d", home, e);
    }
    usleep(500000);
    CGDisplayModeRef after = CGDisplayCopyDisplayMode(home);
    if (before && after && (CGDisplayModeGetWidth(before) != CGDisplayModeGetWidth(after) || CGDisplayModeGetPixelWidth(before) != CGDisplayModeGetPixelWidth(after))) {
      CGError e = kCGErrorFailure;
      if (CGBeginDisplayConfiguration(&c) == kCGErrorSuccess && c) {
        CGConfigureDisplayWithDisplayMode(c, home, before, NULL);
        e = CGCompleteDisplayConfiguration(c, kCGConfigureForAppOnly);
      }
      logmsg(@"park: mirroring changed display %u from %zux%zu to %zux%zu; set it back -> %d", home, CGDisplayModeGetWidth(before),
             CGDisplayModeGetHeight(before), CGDisplayModeGetWidth(after), CGDisplayModeGetHeight(after), e);
    }
    if (before) CGDisplayModeRelease(before);
    if (after) CGDisplayModeRelease(after);
  }
  if (!gActive) writeJSON(physicalPath(), @{@"physical": currentPhysical()});
  wakeDisplays();
}

static void endSession(NSString *why) {
  if (!gActive) return;
  logmsg(@"session ending: %@", why);
  gActive = NO;
  if (gVerifyTimer) dispatch_source_cancel(gVerifyTimer);
  if (gWatchTimer) dispatch_source_cancel(gWatchTimer);
  gVerifyTimer = gWatchTimer = nil;
  parkLayout();
  if (gNoDisplaySleep) IOPMAssertionRelease(gNoDisplaySleep);
  if (gNoSystemSleep) IOPMAssertionRelease(gNoSystemSleep);
  gNoDisplaySleep = gNoSystemSleep = 0;
  [gState removeObjectForKey:@"ready"];
  publishState();
  logDisplays(@"displays after park:");
}

// Watches Sunshine's log for "CLIENT CONNECTED" / "CLIENT DISCONNECTED" so the
// session ends when the last client leaves even if Moonlight only disconnects
// (Sunshine runs the undo command only on "Quit").
static void startSunshineWatch(int connectTimeout, int grace) {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *path = gSunshineLog;
  __block unsigned long long offset = [[fm attributesOfItemAtPath:path error:nil] fileSize];
  __block int sessions = 0;
  __block BOOL everConnected = NO;
  __block NSDate *idleSince = [NSDate date];
  logmsg(@"watching %@ from offset %llu (connect timeout %ds, grace %ds)", path, offset, connectTimeout, grace);

  dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
  dispatch_source_set_event_handler(t, ^{
    unsigned long long size = [[fm attributesOfItemAtPath:path error:nil] fileSize];
    if (size < offset) offset = 0;  // rotated or truncated
    if (size > offset) {
      NSFileHandle *h = [NSFileHandle fileHandleForReadingAtPath:path];
      [h seekToFileOffset:offset];
      NSData *data = [h readDataToEndOfFile];
      [h closeFile];
      // Consume whole lines only; a line still being written is read next time.
      const char *bytes = data.bytes;
      NSUInteger end = data.length;
      while (end > 0 && bytes[end - 1] != '\n') end--;
      offset += end;
      NSData *whole = [data subdataWithRange:NSMakeRange(0, end)];
      NSString *text = [[NSString alloc] initWithData:whole encoding:NSUTF8StringEncoding] ?: [[NSString alloc] initWithData:whole encoding:NSISOLatin1StringEncoding] ?: @"";
      for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        int ev = sunshineLineEvent(line);
        if (ev > 0) {
          sessions++;
          everConnected = YES;
          logmsg(@"sunshine: client connected (sessions=%d)", sessions);
        } else if (ev < 0) {
          if (sessions > 0) sessions--;
          idleSince = [NSDate date];
          logmsg(@"sunshine: client disconnected (sessions=%d)", sessions);
        }
      }
    }
    if (sessions > 0) return;
    NSTimeInterval idle = -[idleSince timeIntervalSinceNow];
    if (everConnected && idle >= grace) {
      endSession([NSString stringWithFormat:@"no client for %ds after disconnect", grace]);
    } else if (!everConnected && idle >= connectTimeout) {
      endSession([NSString stringWithFormat:@"no client connected within %ds", connectTimeout]);
    }
  });
  dispatch_resume(t);
  gWatchTimer = t;
}

static void startSession(NSDictionary *req) {
  int width = [req[@"width"] intValue], height = [req[@"height"] intValue], fps = [req[@"fps"] intValue];
  int scale = [req[@"scale"] intValue];
  NSString *sid = req[@"id"] ?: @"";
  if (gActive) endSession(@"replaced by a new session");

  wakeDisplays();
  IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep, kIOPMAssertionLevelOn, CFSTR("sunshine-vdisplay session"), &gNoDisplaySleep);
  IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep, kIOPMAssertionLevelOn, CFSTR("sunshine-vdisplay session"), &gNoSystemSleep);
  for (int i = 0; i < 50 && CGDisplayIsAsleep(CGMainDisplayID()); i++) usleep(100000);

  gPrivacy = (PrivacyMode) [req[@"privacy"] intValue];
  // With the lid closed and the external display disabled, macOS sees a closed
  // laptop with no display and puts the Mac to sleep ("Clamshell Sleep"), which
  // no assertion prevents. Use mirror + black there instead.
  if (gPrivacy == PrivacyDisable && lidClosed() && !getenv("VDISPLAY_FORCE_DISABLE")) {
    logmsg(@"lid is closed: 'disable' would trigger Clamshell Sleep, using 'black' instead");
    gPrivacy = PrivacyBlack;
  }
  if (scale == 2 && ((width % 2) || (height % 2))) scale = 1;
  logmsg(@"session start: %dx%d@%d scale=%d zoom=%@ privacy=%d id=%@", width, height, fps, scale, req[@"zoom"] ?: @(scale), gPrivacy, sid);
  logDisplays(@"displays before:");

  gPhysical = [NSMutableArray array];
  gOrigins = [NSMutableDictionary dictionary];
  for (NSNumber *n in currentPhysical()) {
    CGRect b = CGDisplayBounds(n.unsignedIntValue);
    gOrigins[n] = [NSValue valueWithPoint:NSMakePoint(b.origin.x, b.origin.y)];
  }
  rememberPhysical();

  gActive = YES;
  gState[@"session"] = sid;
  [gState removeObjectForKey:@"ready"];
  [gState removeObjectForKey:@"error"];
  publishState();  // the guard reads this; it must say "active" before anything is hidden
  // Take the virtual display out of the mirror set first: a mirrored display
  // cannot change mode on its own.
  CGDisplayConfigRef c = NULL;
  if (CGBeginDisplayConfiguration(&c) == kCGErrorSuccess && c) {
    CGConfigureDisplayMirrorOfDisplay(c, gVirtualID, kCGNullDirectDisplay);
    CGCompleteDisplayConfiguration(c, kCGConfigureForAppOnly);
  }
  // WindowServer publishes the new mode list a moment after applySettings, and
  // only while our run loop gets to process the reconfiguration.
  // The mode list this process sees stays stale after applySettings (a fresh
  // process sees the new one), so the mode is selected by a short-lived helper
  // run of ourselves ("vdisplay setmode ...").
  BOOL modeOK = NO;
  NSArray *modeArgs = @[@"setmode", @(gVirtualID).stringValue, @(width / scale).stringValue, @(height / scale).stringValue,
                        @(width).stringValue, @(fps).stringValue];
  for (int attempt = 0; attempt < 3 && !modeOK; attempt++) {
    applySettings(width, height, fps, scale);
    for (int i = 0; i < 10 && !modeOK; i++) {
      CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, false);
      modeOK = runTool(selfPath(), modeArgs) == 0;
    }
  }
  CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.3, false);

  if (gPrivacy == PrivacyDisable) {
    pid_t g = spawnDetached(@[@"guard", @(getpid()).stringValue]);
    logmsg(@"guard process started: pid=%d", g);
  }
  applyLayout();
  usleep(500000);
  // Fail closed: report ready only when the physical displays are verifiably hidden.
  for (int i = 0; i < 4 && !privacyVerified(); i++) {
    logmsg(@"privacy not in effect yet, re-applying (try %d)", i + 1);
    applyLayout();
    usleep(700000);
  }
  logDisplays(@"displays after:");

  CGDisplayModeRef m = CGDisplayCopyDisplayMode(gVirtualID);
  gState[@"session"] = sid;
  gState[@"requested"] = [NSString stringWithFormat:@"%dx%d@%d", width, height, fps];
  gState[@"logical"] = [NSString stringWithFormat:@"%zux%zu", m ? CGDisplayModeGetWidth(m) : 0, m ? CGDisplayModeGetHeight(m) : 0];
  gState[@"pixel"] = [NSString stringWithFormat:@"%zux%zu", m ? CGDisplayModeGetPixelWidth(m) : 0, m ? CGDisplayModeGetPixelHeight(m) : 0];
  gState[@"refresh"] = @(m ? CGDisplayModeGetRefreshRate(m) : 0);
  gState[@"privacy"] = @[@"none", @"black", @"disable"][gPrivacy];
  if (m) CGDisplayModeRelease(m);

  if (!modeOK || !privacyVerified()) {
    gState[@"error"] = modeOK ? @"could not hide the physical displays" : @"could not set the requested mode";
    endSession(gState[@"error"]);
    return;
  }
  [gState removeObjectForKey:@"error"];
  gState[@"ready"] = @YES;
  publishState();

  // Night Shift, True Tone, a wake or a newly attached display can undo the
  // hiding. Check every second, put it back, and end the session if it will
  // not stay hidden.
  __block int failures = 0;
  dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
  dispatch_source_set_event_handler(t, ^{
    if (!gActive) return;
    if (privacyVerified()) {
      failures = 0;
      return;
    }
    failures++;
    logmsg(@"physical display is not hidden (check %d), re-applying", failures);
    if (failures >= 5) {
      endSession(@"physical displays would not stay hidden");
      return;
    }
    applyLayout();
  });
  dispatch_resume(t);
  gVerifyTimer = t;

  if ([req[@"sunshine_log"] length]) gSunshineLog = req[@"sunshine_log"];
  if ([req[@"watch"] boolValue]) startSunshineWatch([req[@"connect_timeout"] intValue], [req[@"grace"] intValue]);
}

static void reconfigCallback(CGDirectDisplayID d, CGDisplayChangeSummaryFlags flags, void *info) {
  if (d == gVirtualID || isOurVirtual(d) || !(flags & (kCGDisplayAddFlag | kCGDisplayRemoveFlag))) return;
  if (gReapplyScheduled) return;
  gReapplyScheduled = YES;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    gReapplyScheduled = NO;
    logmsg(@"physical display %u was added or removed; re-applying the %@ layout", d, gActive ? @"session" : @"parked");
    if (gActive) applyLayout();
    else parkLayout();
  });
}

// Sunshine cannot capture a display that appeared after it started capturing,
// so a Sunshine older than our display has to be restarted once (only while no
// client is connected).
static void restartSunshineIfStale(void) {
  NSString *bundle = nil;
  NSDictionary<NSNumber *, NSNumber *> *procs = sunshineProcesses(&bundle);
  if (!procs.count) return;
  double newest = 0;
  for (NSNumber *t in procs.allValues) newest = MAX(newest, t.doubleValue);
  if (newest > gCreated) return;
  if (gActive || !sunshineIdle(gSunshineLog)) {
    logmsg(@"Sunshine predates the virtual display but a client is connected; will retry the restart in 30s");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      restartSunshineIfStale();
    });
    return;
  }
  // Only ever relaunch the app at the expected location, never a path taken
  // from whatever process happens to match.
  NSString *expected = [[[NSProcessInfo processInfo] environment][@"VDISPLAY_SUNSHINE_APP"] ?: @"/Applications/Sunshine.app" stringByStandardizingPath];
  if (![[bundle stringByStandardizingPath] isEqual:expected]) {
    logmsg(@"Sunshine predates the virtual display but runs from %@, not %@; not restarting it. Restart Sunshine yourself.", bundle, expected);
    return;
  }
  logmsg(@"Sunshine (pids %@) started before the virtual display existed and cannot capture it; restarting Sunshine", procs.allKeys);
  for (NSNumber *p in procs) kill(p.intValue, SIGTERM);
  for (int i = 0; i < 50 && sunshineProcesses(NULL).count; i++) usleep(100000);
  for (NSNumber *p in sunshineProcesses(NULL)) kill(p.intValue, SIGKILL);
  usleep(500000);
  NSTask *task = [[NSTask alloc] init];
  task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
  task.arguments = @[@"-g", @"-a", bundle];
  NSError *err = nil;
  [task launchAndReturnError:&err];
  logmsg(@"relaunched %@%@", bundle, err ? [NSString stringWithFormat:@" (error: %@)", err] : @"");
}

static int cmdDaemon(NSString *sunshineLog) {
  if (!NSClassFromString(@"CGVirtualDisplay")) {
    logmsg(@"CGVirtualDisplay is not available on this macOS");
    return 1;
  }
  NSDictionary *old = readJSON(statePath());
  pid_t other = [old[@"pid"] intValue];
  if (other != getpid() && pidAlive(other) && processStart(other) == [old[@"pid_start"] longValue]) {
    logmsg(@"daemon already running (pid %d)", other);
    return 0;
  }
  gSunshineLog = sunshineLog;
  gState = [NSMutableDictionary dictionary];
  gPhysical = [NSMutableArray array];
  gOrigins = [NSMutableDictionary dictionary];

  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];

  // Display configuration calls stall for 10 s each while the displays are asleep.
  wakeDisplays();
  for (int i = 0; i < 50 && CGDisplayIsAsleep(CGMainDisplayID()); i++) usleep(100000);
  logDisplays(@"daemon start, displays:");

  CGVirtualDisplayDescriptor *desc = [[CGVirtualDisplayDescriptor alloc] init];
  desc.name = @"Sunshine Virtual Display";
  desc.vendorID = kVendorID;
  desc.productID = kProductID;
  desc.serialNum = kSerial;
  desc.maxPixelsWide = 7680;
  desc.maxPixelsHigh = 4320;
  // Fixed physical size; WindowServer rejects implausible dimensions.
  desc.sizeInMillimeters = CGSizeMake(597, 336);
  desc.whitePoint = CGPointMake(0.3127, 0.3290);
  desc.redPrimary = CGPointMake(0.64, 0.33);
  desc.greenPrimary = CGPointMake(0.30, 0.60);
  desc.bluePrimary = CGPointMake(0.15, 0.06);
  [desc setDispatchQueue:dispatch_get_main_queue()];
  desc.terminationHandler = ^(id a, id b) {
    logmsg(@"virtual display terminated by the system");
  };
  gDisplay = [[CGVirtualDisplay alloc] initWithDescriptor:desc];
  gDescriptor = desc;
  if (!gDisplay || !applySettings(1920, 1080, 60, 1) || gDisplay.displayID == 0) {
    logmsg(@"failed to create the virtual display");
    return 1;
  }
  gVirtualID = gDisplay.displayID;

  // Make sure WindowServer lists it (Lumen does this explicitly).
  CGDisplayConfigRef c = NULL;
  if (SLSBeginDisplayConfiguration(&c) == kCGErrorSuccess && c) {
    SLSConfigureDisplayEnabled(c, gVirtualID, true);
    SLSCompleteDisplayConfiguration(c, kCGConfigureForAppOnly, 0);
  }
  for (int i = 0; i < 30 && !CGDisplayIsOnline(gVirtualID); i++) usleep(100000);
  usleep(500000);
  gCreated = [[NSDate date] timeIntervalSince1970];
  logmsg(@"virtual display created: id=%u", gVirtualID);

  parkLayout();  // also re-enables physical displays an earlier run left disabled
  usleep(500000);
  logDisplays(@"parked, displays:");
  gState[@"parked"] = @YES;
  publishState();

  void (^onSignal)(int, dispatch_block_t) = ^(int sig, dispatch_block_t block) {
    signal(sig, SIG_IGN);
    dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, sig, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(s, block);
    dispatch_resume(s);
    CFRetain((__bridge CFTypeRef) s);
  };
  onSignal(SIGUSR1, ^{
    NSDictionary *req = readJSON([stateDir() stringByAppendingPathComponent:@"request.json"]);
    if (req) startSession(req);
  });
  onSignal(SIGUSR2, ^{
    endSession(@"down requested");
  });
  dispatch_block_t quit = ^{
    endSession(@"daemon stopping");
    logmsg(@"daemon stopping");
    gDisplay = nil;
    gDescriptor = nil;
    usleep(300000);
    [[NSFileManager defaultManager] removeItemAtPath:statePath() error:nil];
    exit(0);
  };
  onSignal(SIGTERM, quit);
  onSignal(SIGINT, quit);
  onSignal(SIGHUP, quit);

  CGDisplayRegisterReconfigurationCallback(reconfigCallback, NULL);

  // While idle, the virtual display must stay tucked away as a mirror. If a
  // lid, cable or wake changed the layout and left it as a separate extended
  // display (where the pointer and windows could wander), park it again.
  dispatch_source_t idle = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(idle, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC, NSEC_PER_SEC / 5);
  dispatch_source_set_event_handler(idle, ^{
    if (gActive || gReapplyScheduled || CGDisplayIsAsleep(CGMainDisplayID())) return;
    if (currentPhysical().count && CGDisplayMirrorsDisplay(gVirtualID) == kCGNullDirectDisplay) {
      logmsg(@"idle: the virtual display is no longer parked; parking it again");
      parkLayout();
      logDisplays(@"parked, displays:");
    }
  });
  dispatch_resume(idle);
  CFRetain((__bridge CFTypeRef) idle);

  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    restartSunshineIfStale();
  });

  CFRunLoopRun();
  return 0;
}

// ---- Client commands ---------------------------------------------------------

// The pid in the state file is trusted only if that process started when the
// daemon said it did (guards against a stale file and pid reuse).
static pid_t daemonPid(void) {
  NSDictionary *s = readJSON(statePath());
  pid_t pid = [s[@"pid"] intValue];
  if (!pidAlive(pid)) return 0;
  long start = processStart(pid);
  return (start != 0 && start == [s[@"pid_start"] longValue]) ? pid : 0;
}

static BOOL sessionActive(void) {
  return daemonPid() && [readJSON(statePath())[@"active"] boolValue];
}

static pid_t ensureDaemon(NSString *sunshineLog, BOOL *startedNow) {
  pid_t pid = daemonPid();
  if (startedNow) *startedNow = NO;
  if (pid) return pid;
  [[NSFileManager defaultManager] removeItemAtPath:statePath() error:nil];
  pid = spawnDetached(@[@"daemon", @"--sunshine-log", sunshineLog]);
  if (!pid) return 0;
  if (startedNow) *startedNow = YES;
  for (int i = 0; i < 200; i++) {
    usleep(100000);
    NSDictionary *s = readJSON(statePath());
    if ([s[@"parked"] boolValue] && [s[@"pid"] intValue] == pid) return daemonPid();
    if (!pidAlive(pid)) break;
  }
  fprintf(stderr, "vdisplay: daemon did not come up, see %s\n", logPath().UTF8String);
  return 0;
}

static int cmdDown(void) {
  pid_t pid = daemonPid();
  if (!pid || !sessionActive()) {
    printf("no session\n");
    return 0;
  }
  kill(pid, SIGUSR2);
  for (int i = 0; i < 150 && sessionActive(); i++) usleep(100000);
  printf(sessionActive() ? "session did not end, see the log\n" : "session ended\n");
  return sessionActive() ? 1 : 0;
}

static int cmdUp(NSDictionary *req, NSString *sunshineLog) {
  BOOL startedNow = NO;
  pid_t pid = ensureDaemon(sunshineLog, &startedNow);
  if (!pid) return 1;
  if (startedNow) {
    double created = [readJSON(statePath())[@"created"] doubleValue], newest = 0;
    for (NSNumber *t in sunshineProcesses(NULL).allValues) newest = MAX(newest, t.doubleValue);
    if (newest > 0 && newest < created) {
      fprintf(stderr, "vdisplay: the daemon was not running, so the virtual display was created after Sunshine started and Sunshine "
                      "cannot capture it. The daemon is restarting Sunshine now; connect again in about 15 seconds.\n");
      return 1;
    }
  }
  NSMutableDictionary *r = [req mutableCopy];
  NSString *sid = [[NSUUID UUID] UUIDString];
  r[@"id"] = sid;
  writeJSON([stateDir() stringByAppendingPathComponent:@"request.json"], r);
  kill(pid, SIGUSR1);
  for (int i = 0; i < 200; i++) {
    usleep(100000);
    NSDictionary *s = readJSON(statePath());
    if (![s[@"session"] isEqual:sid]) {
      if (!pidAlive(pid)) break;
      continue;
    }
    if ([s[@"ready"] boolValue] && [s[@"active"] boolValue]) {
      printf("ready display_id=%u %s logical=%s pixel=%s %.0fHz privacy=%s\n", [s[@"display_id"] unsignedIntValue],
             [s[@"requested"] UTF8String], [s[@"logical"] UTF8String], [s[@"pixel"] UTF8String], [s[@"refresh"] doubleValue],
             [s[@"privacy"] UTF8String]);
      return 0;
    }
    if (s[@"error"]) {
      fprintf(stderr, "vdisplay: %s\n", [s[@"error"] UTF8String]);
      return 1;
    }
  }
  fprintf(stderr, "vdisplay: session not ready after 20s, see %s\n", logPath().UTF8String);
  kill(pid, SIGUSR2);
  return 1;
}

static int cmdWait(void) {
  while (sessionActive()) usleep(300000);
  return 0;
}

static int cmdStop(void) {
  pid_t pid = daemonPid();
  if (!pid) {
    printf("daemon not running\n");
    return 0;
  }
  kill(pid, SIGTERM);
  for (int i = 0; i < 150 && pidAlive(pid); i++) usleep(100000);
  if (pidAlive(pid)) kill(pid, SIGKILL);
  printf("daemon stopped\n");
  return 0;
}

static int cmdStatus(void) {
  NSDictionary *s = readJSON(statePath());
  pid_t pid = daemonPid();
  if (!pid) {
    printf("daemon not running\n");
    return 1;
  }
  if (![s[@"active"] boolValue]) {
    printf("daemon pid=%d display_id=%u parked (no session)\n", pid, [s[@"display_id"] unsignedIntValue]);
    return 0;
  }
  printf("daemon pid=%d display_id=%u session requested=%s logical=%s pixel=%s %.0fHz privacy=%s\n", pid,
         [s[@"display_id"] unsignedIntValue], [s[@"requested"] UTF8String], [s[@"logical"] UTF8String], [s[@"pixel"] UTF8String],
         [s[@"refresh"] doubleValue], [s[@"privacy"] UTF8String]);
  return 0;
}

static int cmdList(void) {
  for (NSNumber *n in onlineDisplays()) {
    CGDirectDisplayID d = n.unsignedIntValue;
    printf("%s gamma_black=%d\n", describeDisplay(d).UTF8String, gammaIsBlack(d));
  }
  return 0;
}

static BOOL physicalMissing(void) {
  NSArray *saved = readJSON(physicalPath())[@"physical"];
  if (![saved isKindOfClass:[NSArray class]]) return NO;
  NSArray *online = onlineDisplays();
  for (NSNumber *n in saved) {
    if (![online containsObject:n]) return YES;
  }
  return NO;
}

// Emergency recovery: end any session; if the daemon is gone, start it. Parking
// re-enables physical displays that were left disabled (that only works while
// another real display, ours, exists).
static int cmdRestore(NSString *sunshineLog) {
  wakeDisplays();
  if (sessionActive()) cmdDown();
  if (!daemonPid() && !ensureDaemon(sunshineLog, NULL)) return 1;
  for (int i = 0; i < 30 && physicalMissing(); i++) usleep(100000);
  if (physicalMissing()) {
    // The running daemon parked before the display went missing; restart it.
    cmdStop();
    ensureDaemon(sunshineLog, NULL);
  }
  cmdList();
  return physicalMissing() ? 1 : 0;
}

// Used with the "disable" privacy method: waits for the daemon to die; if it
// left physical displays off, brings them back.
static int cmdGuard(pid_t pid, NSString *sunshineLog) {
  while (pidAlive(pid)) {
    if (![readJSON(statePath())[@"active"] boolValue]) return 0;  // session ended cleanly
    usleep(200000);
  }
  usleep(1500000);
  for (int attempt = 1; attempt <= 5 && physicalMissing(); attempt++) {
    logmsg(@"guard: daemon %d is gone and a physical display is still off; restoring (attempt %d)", pid, attempt);
    cmdRestore(sunshineLog);
    sleep(2);
  }
  if (physicalMissing()) logmsg(@"guard: could not bring the physical display back; run 'vdisplay restore'");
  return 0;
}

static NSString *agentPath(void) {
  return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents/local.sunshine-vdisplay.plist"];
}

// Starts the daemon at login (before or after Sunshine; it restarts a stale
// Sunshine itself) and keeps it running.
static int cmdInstallAgent(void) {
  char exe[4096];
  uint32_t size = sizeof(exe);
  extern int _NSGetExecutablePath(char *, uint32_t *);
  if (_NSGetExecutablePath(exe, &size) != 0) return 1;
  NSDictionary *plist = @{
    @"Label": @"local.sunshine-vdisplay",
    @"ProgramArguments": @[[@(exe) stringByResolvingSymlinksInPath], @"daemon"],
    @"RunAtLoad": @YES,
    @"KeepAlive": @YES,
    @"LimitLoadToSessionType": @"Aqua",
    @"ProcessType": @"Interactive",
  };
  cmdStop();
  [[NSFileManager defaultManager] createDirectoryAtPath:[agentPath() stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
  [plist writeToFile:agentPath() atomically:YES];
  NSString *domain = [NSString stringWithFormat:@"gui/%d", getuid()];
  runTool(@"/bin/launchctl", @[@"bootout", domain, agentPath()]);
  int rc = runTool(@"/bin/launchctl", @[@"bootstrap", domain, agentPath()]);
  printf("launch agent %s -> %d\n", agentPath().UTF8String, rc);
  return rc;
}

static int cmdUninstallAgent(void) {
  NSString *domain = [NSString stringWithFormat:@"gui/%d", getuid()];
  runTool(@"/bin/launchctl", @[@"bootout", domain, agentPath()]);
  [[NSFileManager defaultManager] removeItemAtPath:agentPath() error:nil];
  cmdStop();
  printf("launch agent removed\n");
  return 0;
}

static void usage(void) {
  fprintf(stderr,
          "usage: vdisplay up [--width W --height H --fps F] [--privacy black|disable|none] [--scale auto|1|2|N.N]\n"
          "                   [--no-watch] [--grace SEC] [--connect-timeout SEC] [--sunshine-log PATH]\n"
          "       vdisplay wait | down | status | list | restore | stop\n"
          "       vdisplay install-agent | uninstall-agent\n"
          "W, H and F default to SUNSHINE_CLIENT_WIDTH, SUNSHINE_CLIENT_HEIGHT and SUNSHINE_CLIENT_FPS.\n"
          "--scale takes a magnification from 1 to 3; a fraction such as 1.5 renders a W/1.5 x H/1.5 workspace at 2x pixels.\n"
          "Defaults for the other options can be set with VDISPLAY_PRIVACY, VDISPLAY_SCALE and VDISPLAY_GRACE.\n");
}

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    if (argc < 2) {
      usage();
      return 2;
    }
    NSString *cmd = @(argv[1]);
    NSDictionary *env = [[NSProcessInfo processInfo] environment];
    int width = [env[@"SUNSHINE_CLIENT_WIDTH"] intValue];
    int height = [env[@"SUNSHINE_CLIENT_HEIGHT"] intValue];
    int fps = [env[@"SUNSHINE_CLIENT_FPS"] intValue];
    NSString *privacyName = env[@"VDISPLAY_PRIVACY"] ?: @"black";
    NSString *scaleName = env[@"VDISPLAY_SCALE"] ?: @"auto";
    int grace = env[@"VDISPLAY_GRACE"] ? [env[@"VDISPLAY_GRACE"] intValue] : 10;
    int connectTimeout = 120;
    BOOL watch = YES;
    NSString *sunshineLog = [NSHomeDirectory() stringByAppendingPathComponent:@".config/sunshine/sunshine.log"];

    int first = [cmd isEqual:@"guard"] ? 3 : [cmd isEqual:@"setmode"] ? argc : 2;
    for (int i = first; i < argc; i++) {
      NSString *a = @(argv[i]);
      NSString *v = (i + 1 < argc) ? @(argv[i + 1]) : nil;
      if ([a isEqual:@"--no-watch"]) {
        watch = NO;
        continue;
      }
      if (!v) {
        usage();
        return 2;
      }
      if ([a isEqual:@"--width"]) width = v.intValue;
      else if ([a isEqual:@"--height"]) height = v.intValue;
      else if ([a isEqual:@"--fps"]) fps = v.intValue;
      else if ([a isEqual:@"--privacy"]) privacyName = v;
      else if ([a isEqual:@"--scale"]) scaleName = v;
      else if ([a isEqual:@"--grace"]) grace = v.intValue;
      else if ([a isEqual:@"--connect-timeout"]) connectTimeout = v.intValue;
      else if ([a isEqual:@"--sunshine-log"]) sunshineLog = v;
      else {
        usage();
        return 2;
      }
      i++;
    }

    if ([cmd isEqual:@"daemon"]) return cmdDaemon(sunshineLog);
    if ([cmd isEqual:@"down"]) return cmdDown();
    if ([cmd isEqual:@"wait"]) return cmdWait();
    if ([cmd isEqual:@"stop"]) return cmdStop();
    if ([cmd isEqual:@"status"]) return cmdStatus();
    if ([cmd isEqual:@"list"]) return cmdList();
    if ([cmd isEqual:@"restore"]) return cmdRestore(sunshineLog);
    if ([cmd isEqual:@"install-agent"]) return cmdInstallAgent();
    if ([cmd isEqual:@"uninstall-agent"]) return cmdUninstallAgent();
    if ([cmd isEqual:@"setmode"] && argc == 7) {
      return selectMode(atoi(argv[2]), atoi(argv[3]), atoi(argv[4]), atoi(argv[5]), atoi(argv[6])) ? 0 : 1;
    }
    if ([cmd isEqual:@"guard"] && argc >= 3) return cmdGuard(atoi(argv[2]), sunshineLog);
    if (![cmd isEqual:@"up"]) {
      usage();
      return 2;
    }

    if (width < 320 || height < 200 || width > 7680 || height > 4320 || fps < 10 || fps > 240) {
      fprintf(stderr, "vdisplay: need a resolution and refresh rate (got %dx%d@%d)\n", width, height, fps);
      usage();
      return 2;
    }
    NSUInteger p = [@[@"none", @"black", @"disable"] indexOfObject:privacyName];
    // --scale is how much larger things look than at 1 pixel per point.
    // 1 and 2 map directly to a plain and a HiDPI mode of the requested size.
    // Anything in between (1.5, say) is done the way macOS does its "scaled"
    // resolutions: a workspace of W/zoom x H/zoom points is rendered at 2x
    // pixels, and Sunshine scales the capture down to the size the client asked for.
    char *zoomEnd = NULL;
    double zoom = [scaleName isEqual:@"auto"] ? (width >= 3000 ? 2 : 1) : strtod(scaleName.UTF8String, &zoomEnd);
    if (p == NSNotFound || (zoomEnd && (*zoomEnd || zoomEnd == scaleName.UTF8String)) || !(zoom >= 1 && zoom <= 3)) {
      usage();
      return 2;
    }
    int scale = zoom == 1 ? 1 : 2;
    if (zoom != 1 && zoom != 2) {
      width = (int) lround(width / zoom) * 2;
      height = (int) lround(height / zoom) * 2;
      if (width > 7680 || height > 4320) {
        fprintf(stderr, "vdisplay: --scale %s needs a %dx%d pixel display, which is too large\n", scaleName.UTF8String, width, height);
        return 2;
      }
    }
    return cmdUp(@{
      @"width": @(width), @"height": @(height), @"fps": @(fps), @"scale": @(scale), @"zoom": @(zoom), @"privacy": @(p), @"watch": @(watch),
      @"grace": @(grace), @"connect_timeout": @(connectTimeout), @"sunshine_log": sunshineLog
    }, sunshineLog);
  }
}
