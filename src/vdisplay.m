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

// The only Sunshine this tool ever starts or restarts.
static NSString *sunshineApp(void) {
  return [[[NSProcessInfo processInfo] environment][@"VDISPLAY_SUNSHINE_APP"] ?: @"/Applications/Sunshine.app" stringByStandardizingPath];
}

static NSString *defaultSunshineLog(void) {
  return [NSHomeDirectory() stringByAppendingPathComponent:@".config/sunshine/sunshine.log"];
}

// Every start of the Sunshine binary (even "Sunshine --version") renames
// sunshine.log to sunshine.log.1 and begins a new file, while a Sunshine that
// is already running keeps writing to the renamed one. So the default path is
// only a hint: the log that counts is the file the running Sunshine has open.
// A path given explicitly (--sunshine-log) is used as it is.
static NSString *liveSunshineLog(NSString *configured) {
  if (![configured isEqual:defaultSunshineLog()]) return configured;
  NSString *dir = [[configured stringByDeletingLastPathComponent] stringByResolvingSymlinksInPath];
  NSDictionary<NSNumber *, NSNumber *> *procs = sunshineProcesses(NULL);
  NSString *found = nil;
  double newest = 0;
  for (NSNumber *p in procs) {
    int size = proc_pidinfo(p.intValue, PROC_PIDLISTFDS, 0, NULL, 0);
    if (size <= 0) continue;
    struct proc_fdinfo *fds = malloc(size);
    size = proc_pidinfo(p.intValue, PROC_PIDLISTFDS, 0, fds, size);
    for (int i = 0; i < size / (int) sizeof(struct proc_fdinfo); i++) {
      if (fds[i].proc_fdtype != PROX_FDTYPE_VNODE) continue;
      struct vnode_fdinfowithpath v;
      if (proc_pidfdinfo(p.intValue, fds[i].proc_fd, PROC_PIDFDVNODEPATHINFO, &v, sizeof(v)) != sizeof(v)) continue;
      NSString *path = @(v.pvip.vip_path);
      if (![path.lastPathComponent hasPrefix:@"sunshine.log"]) continue;
      if (![[[path stringByDeletingLastPathComponent] stringByResolvingSymlinksInPath] isEqual:dir]) continue;
      if (procs[p].doubleValue >= newest) {
        newest = procs[p].doubleValue;
        found = path;
      }
    }
    free(fds);
  }
  return found ?: configured;
}

// Sunshine's own answer to "is anything running?", from its unauthenticated
// serverinfo page. 1 = free, 0 = busy (an app is running, with or without a
// client), -1 = no answer.
static int sunshineServerState(void) {
  int port = [[[NSProcessInfo processInfo] environment][@"VDISPLAY_SUNSHINE_PORT"] intValue];
  if (!port) {
    NSString *conf = [NSString stringWithContentsOfFile:[NSHomeDirectory() stringByAppendingPathComponent:@".config/sunshine/sunshine.conf"] encoding:NSUTF8StringEncoding error:nil];
    for (NSString *line in [conf componentsSeparatedByString:@"\n"]) {
      NSArray<NSString *> *kv = [line componentsSeparatedByString:@"="];
      if (kv.count == 2 && [[kv[0] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] isEqual:@"port"]) port = kv[1].intValue;
    }
  }
  if (port <= 0 || port > 65535) port = 47989;
  NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
  cfg.timeoutIntervalForRequest = 3;
  cfg.timeoutIntervalForResource = 4;
  NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  __block int state = -1;
  NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d/serverinfo", port]];
  [[session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
    NSString *body = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if ([body containsString:@"<state>SUNSHINE_SERVER_FREE</state>"]) state = 1;
    else if ([body containsString:@"<state>"]) state = 0;
    dispatch_semaphore_signal(sem);
  }] resume];
  dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
  [session invalidateAndCancel];
  return state;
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
  NSData *data = [NSData dataWithContentsOfFile:liveSunshineLog(logFile)];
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

// ---- A Sunshine that broke itself ---------------------------------------------
//
// Sunshine keeps its running app in one object (proc_t in its src/process.cpp)
// that several of its threads use without a lock. When a client quits the app,
// one thread stops it and runs the "undo" commands. If another thread asks "is
// the app running?" in that moment, it finds the app gone and runs the same
// clean-up a second time. Both then step the same "next undo command" pointer
// back, past the start of the list. From then on every launch request fails
// (the log says "Property tree is empty") until Sunshine is restarted. Seen
// with Sunshine 2026.1226.45032.
//
// Nothing outside Sunshine can prevent that for certain, so the daemon reads
// the log for the two signs and restarts Sunshine while nobody is connected.

static NSString *gBrokenWhy;  // why Sunshine has to be restarted; nil while its log shows nothing wrong
static BOOL gUndoSeen;  // our undo command ran since our last do command
static NSNumber *gScanFile;  // the log being read, by file number: every start of Sunshine begins a new file
static NSNumber *gScanDone;  // the log of the Sunshine that was restarted for this: not read again
static unsigned long long gScanOffset;
static NSMutableData *gScanRest;  // a last line that is not complete yet

// What one line of Sunshine's log says about that. Like sunshineLineEvent(),
// only a whole line in Sunshine's own format counts. Returns the reason when
// this line shows that Sunshine is broken.
static NSString *sunshineBrokenLine(NSString *line, NSString *exe, BOOL *undoSeen) {
  static NSRegularExpression *re;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    re = [NSRegularExpression regularExpressionWithPattern:@"^\\[\\d{4}-\\d{2}-\\d{2} \\d{2}:\\d{2}:\\d{2}\\.\\d{3}\\]: (Info|Error): (.*?)\\r?$" options:0 error:nil];
  });
  NSTextCheckingResult *m = [re firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
  if (!m) return nil;
  BOOL error = [[line substringWithRange:[m rangeAtIndex:1]] isEqual:@"Error"];
  NSString *text = [line substringWithRange:[m rangeAtIndex:2]];
  if (error) return [text hasPrefix:@"Property tree is empty."] ? @"a launch request failed with \"Property tree is empty\"" : nil;
  if ([text hasPrefix:[NSString stringWithFormat:@"Executing Do Cmd: [%@ up", exe]]) {
    *undoSeen = NO;
  } else if ([text isEqual:[NSString stringWithFormat:@"Executing Undo Cmd: [%@ down]", exe]]) {
    if (*undoSeen) return @"it ran the clean-up after a session twice";
    *undoSeen = YES;
  }
  return nil;
}

static void forgetSunshineLog(void) {
  gBrokenWhy = nil;
  gUndoSeen = NO;
  gScanFile = nil;
  gScanOffset = 0;
  gScanRest = [NSMutableData data];
}

// Takes the next bytes of the log. A line can arrive in two pieces, and a
// broken Sunshine writes bytes that are not text.
static void scanSunshineBytes(NSData *chunk, NSString *exe) {
  if (!gScanRest) gScanRest = [NSMutableData data];
  [gScanRest appendData:chunk];
  const char *bytes = gScanRest.bytes;
  NSUInteger start = 0, len = gScanRest.length;
  for (NSUInteger i = 0; i < len; i++) {
    if (bytes[i] != '\n') continue;
    NSData *raw = [NSData dataWithBytes:bytes + start length:i - start];
    start = i + 1;
    NSString *line = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] ?: [[NSString alloc] initWithData:raw encoding:NSISOLatin1StringEncoding];
    NSString *why = line ? sunshineBrokenLine(line, exe, &gUndoSeen) : nil;
    if (why && !gBrokenWhy) gBrokenWhy = why;
  }
  [gScanRest replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
  // Never a line of Sunshine's: do not let it grow without end.
  if (gScanRest.length > 1 << 20) [gScanRest setLength:0];
}

// Reads what Sunshine has written to its log since the last call.
static void scanSunshineLog(NSString *logFile) {
  NSString *path = liveSunshineLog(logFile);
  NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
  if (!attr) return;
  NSNumber *file = attr[NSFileSystemFileNumber];
  if ([file isEqual:gScanDone]) return;
  unsigned long long size = attr.fileSize;
  if (![file isEqual:gScanFile] || size < gScanOffset) {
    forgetSunshineLog();
    gScanFile = file;
  }
  if (size == gScanOffset) return;
  NSFileHandle *h = [NSFileHandle fileHandleForReadingAtPath:path];
  if (!h) return;
  NSData *chunk = nil;
  @try {
    [h seekToFileOffset:gScanOffset];
    chunk = [h readDataOfLength:(NSUInteger) MIN(size - gScanOffset, 8ull << 20)];
  } @catch (NSException *e) {
    chunk = nil;
  }
  [h closeFile];
  if (!chunk.length) return;
  gScanOffset += chunk.length;
  scanSunshineBytes(chunk, [selfPath() stringByResolvingSymlinksInPath]);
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
static BOOL gPanelLeftOff;  // the built-in panel is off because the lid is closed
static double gPanelOffAt;  // when turnPanelOffUnderClosedLid() last turned the panel off
static int gPanelOffStrikes;  // times in a row the panel came back on right after that
static dispatch_source_t gVerifyTimer, gWatchTimer;
static IOPMAssertionID gNoDisplaySleep, gNoSystemSleep;
static NSString *gSunshineLog;
static NSMutableDictionary *gState;

// On-demand mode: no display while idle; one is created when a session starts
// and removed when it ends. Only works with a Sunshine that captures through
// ScreenCaptureKit, which looks the display up again for every stream.
static BOOL gOnDemand;
static NSMutableSet<NSNumber *> *gOurIDs;  // every display ID this process created

static NSString *modePath(void) {
  return [stateDir() stringByAppendingPathComponent:@"mode"];
}
static BOOL onDemandConfigured(void) {
  NSString *m = [NSString stringWithContentsOfFile:modePath() encoding:NSUTF8StringEncoding error:nil];
  return [[m stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] isEqual:@"on-demand"];
}

static void publishState(void) {
  gState[@"on_demand"] = @(gOnDemand);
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

static NSArray<NSNumber *> *savedIDs(NSString *key) {
  NSArray *a = readJSON(physicalPath())[key];
  return [a isKindOfClass:[NSArray class]] ? a : @[];
}

// CGDisplayIsBuiltin() answers only for a display that is online. For any other
// ID, a display that is off or one that no longer exists, it returns an error
// value that reads as true. So the panel's ID is remembered while it is online.
static BOOL isBuiltinPanel(NSNumber *n) {
  if ([onlineDisplays() containsObject:n]) return CGDisplayIsBuiltin(n.unsignedIntValue) == 1;
  return [savedIDs(@"builtin") containsObject:n];
}

// macOS turns the built-in panel off when the lid closes beside another
// display. That is not a display a session left disabled: turning it on again
// would undo clamshell mode.
static BOOL offBecauseLidClosed(NSNumber *n) {
  return lidClosed() && ![onlineDisplays() containsObject:n] && isBuiltinPanel(n);
}

static void savePhysical(NSArray<NSNumber *> *ids) {
  NSArray *online = onlineDisplays();
  NSMutableArray *all = [ids mutableCopy], *builtin = [NSMutableArray array];
  // Keep a panel the closed lid turned off on record, so it is still known
  // when the lid opens.
  for (NSNumber *n in savedIDs(@"physical")) {
    if (![all containsObject:n] && ![online containsObject:n] && offBecauseLidClosed(n)) [all addObject:n];
  }
  for (NSNumber *n in all) {
    if (isBuiltinPanel(n)) [builtin addObject:n];
  }
  writeJSON(physicalPath(), @{@"physical": all, @"builtin": builtin});
}

// The built-in panel, when it is on under a closed lid beside another display.
// macOS can leave it like that, for example after a Screen Sharing session that
// had taken over the displays ends. nil when the panel is the only display
// besides ours: something has to stay on.
static NSNumber *panelOnUnderClosedLid(void) {
  if (!lidClosed()) return nil;
  NSNumber *panel = nil;
  BOOL other = NO;
  for (NSNumber *n in currentPhysical()) {
    if (isBuiltinPanel(n)) panel = n;
    else other = YES;
  }
  return other ? panel : nil;
}

// Turns that panel off, as closing the lid does. If macOS turns it on again
// right away three times in a row, leaves it alone until the lid has been open.
static BOOL turnPanelOffUnderClosedLid(void) {
  if (!lidClosed()) {
    gPanelOffStrikes = 0;
    gPanelOffAt = 0;
    return NO;
  }
  if (gActive || gPanelOffStrikes >= 3) return NO;
  NSNumber *panel = panelOnUnderClosedLid();
  if (!panel || CGDisplayIsAsleep(CGMainDisplayID())) return NO;
  double now = CFAbsoluteTimeGetCurrent();
  gPanelOffStrikes = (gPanelOffAt && now - gPanelOffAt < 15) ? gPanelOffStrikes + 1 : 0;
  if (gPanelOffStrikes >= 3) {
    logmsg(@"lid is closed, but the built-in display %@ keeps coming back on; leaving it on until the lid opens", panel);
    return NO;
  }
  savePhysical(currentPhysical());  // records the panel, so it is still known once it is off
  CGDisplayConfigRef c = NULL;
  if (SLSBeginDisplayConfiguration(&c) != kCGErrorSuccess || !c) return NO;
  SLSConfigureDisplayEnabled(c, panel.unsignedIntValue, false);
  CGError e = SLSCompleteDisplayConfiguration(c, kCGConfigureForSession, 0);
  logmsg(@"lid is closed beside another display: turned the built-in display %@ off -> %d", panel, e);
  gPanelOffAt = now;
  if (e != kCGErrorSuccess) return NO;
  gPanelLeftOff = YES;
  return YES;
}

static void rememberPhysical(void) {
  for (NSNumber *n in currentPhysical()) {
    if (![gPhysical containsObject:n]) [gPhysical addObject:n];
  }
  savePhysical(gPhysical);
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
static BOOL createDisplay(void) {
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
    gDisplay = nil;
    gDescriptor = nil;
    return NO;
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
  if (!gOurIDs) gOurIDs = [NSMutableSet set];
  [gOurIDs addObject:@(gVirtualID)];
  logmsg(@"virtual display created: id=%u", gVirtualID);
  return YES;
}

static void destroyDisplay(void) {
  CGDirectDisplayID old = gVirtualID;
  gDisplay = nil;
  gDescriptor = nil;
  for (int i = 0; i < 30 && old && CGDisplayIsOnline(old); i++) usleep(100000);
  gVirtualID = 0;
  gCreated = 0;
  logmsg(@"virtual display removed: id=%u", old);
}

static void parkLayout(void) {
  CGDisplayConfigRef c = NULL;
  if (SLSBeginDisplayConfiguration(&c) == kCGErrorSuccess && c) {
    BOOL any = NO;
    NSArray *online = onlineDisplays();
    gPanelLeftOff = NO;
    for (NSNumber *n in savedIDs(@"physical")) {
      if ([online containsObject:n]) continue;
      if (offBecauseLidClosed(n)) {
        logmsg(@"lid is closed: leaving the built-in display %@ off", n);
        gPanelLeftOff = YES;
        continue;
      }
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
  if (turnPanelOffUnderClosedLid()) sleep(1);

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
  if (phys.count && gVirtualID) {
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
  if (!gActive) savePhysical(currentPhysical());
  // Lid closed and no real display: the Mac is about to sleep, let it.
  if (currentPhysical().count || !lidClosed()) wakeDisplays();
}

static void endSession(NSString *why) {
  if (!gActive) return;
  logmsg(@"session ending: %@", why);
  gActive = NO;
  if (gVerifyTimer) dispatch_source_cancel(gVerifyTimer);
  if (gWatchTimer) dispatch_source_cancel(gWatchTimer);
  gVerifyTimer = gWatchTimer = nil;
  parkLayout();
  if (gOnDemand) {
    destroyDisplay();
    usleep(500000);
    wakeDisplays();
  }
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
  NSString *configured = gSunshineLog;
  NSDictionary *first = [fm attributesOfItemAtPath:liveSunshineLog(configured) error:nil];
  __block unsigned long long offset = first.fileSize;
  __block unsigned long long inode = first.fileSystemFileNumber;
  __block int sessions = 0;
  __block BOOL everConnected = NO;
  __block NSDate *idleSince = [NSDate date];
  logmsg(@"watching %@ from offset %llu (connect timeout %ds, grace %ds)", liveSunshineLog(configured), offset, connectTimeout, grace);

  dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
  dispatch_source_set_event_handler(t, ^{
    // Follow the file, not the name: a rename (log rotation) keeps the inode
    // and the offset; a different inode is a new Sunshine process.
    NSString *path = liveSunshineLog(configured);
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
    unsigned long long size = attrs.fileSize;
    if (attrs && attrs.fileSystemFileNumber != inode) {
      logmsg(@"sunshine log is now %@ (a new file); its clients are gone", path);
      inode = attrs.fileSystemFileNumber;
      offset = 0;
      if (sessions > 0) idleSince = [NSDate date];
      sessions = 0;
    }
    if (size < offset) offset = 0;  // truncated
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

static BOOL physicalMissing(void);

static void startSession(NSDictionary *req) {
  int width = [req[@"width"] intValue], height = [req[@"height"] intValue], fps = [req[@"fps"] intValue];
  int scale = [req[@"scale"] intValue];
  NSString *sid = req[@"id"] ?: @"";
  if (gActive) endSession(@"replaced by a new session");

  wakeDisplays();
  if (!gDisplay && !createDisplay()) {
    gState[@"session"] = sid;
    gState[@"error"] = @"could not create the virtual display";
    publishState();
    return;
  }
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
  // A display we removed no longer reports our vendor ID, so remember the IDs.
  if (d == gVirtualID || isOurVirtual(d) || [gOurIDs containsObject:@(d)] || !(flags & (kCGDisplayAddFlag | kCGDisplayRemoveFlag))) return;
  if (gReapplyScheduled) return;
  gReapplyScheduled = YES;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    gReapplyScheduled = NO;
    logmsg(@"physical display %u was added or removed; re-applying the %@ layout", d, gActive ? @"session" : @"parked");
    if (gActive) applyLayout();
    else parkLayout();
  });
}

// Stops every Sunshine process of this user and opens the app again. Callers
// check first that nobody is connected.
static void relaunchSunshine(void) {
  for (NSNumber *p in sunshineProcesses(NULL)) kill(p.intValue, SIGTERM);
  for (int i = 0; i < 50 && sunshineProcesses(NULL).count; i++) usleep(100000);
  for (NSNumber *p in sunshineProcesses(NULL)) kill(p.intValue, SIGKILL);
  usleep(500000);
  NSTask *task = [[NSTask alloc] init];
  task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
  task.arguments = @[@"-g", @"-a", sunshineApp()];
  NSError *err = nil;
  [task launchAndReturnError:&err];
  logmsg(@"relaunched %@%@", sunshineApp(), err ? [NSString stringWithFormat:@" (error: %@)", err] : @"");
}

// Why Sunshine must not be restarted now, or nil. Two independent signs are
// needed before it is: its log (the file it really writes) shows no connected
// client, and its serverinfo page says no app is running. No answer is retried
// a few times before the log alone decides, because a Sunshine that does not
// answer may be hung.
static NSString *sunshineBusy(int *unanswered) {
  if (gActive) return @"a session is active";
  if (!sunshineIdle(gSunshineLog)) return @"its log shows a connected client";
  int state = sunshineServerState();
  if (state == 0) return @"it reports a running app";
  if (state < 0 && ++*unanswered <= 3) return @"it does not answer on its serverinfo port";
  *unanswered = 0;
  return nil;
}

// Restarts a Sunshine whose log shows that it broke itself (see "A Sunshine
// that broke itself"), as soon as nobody is connected. Called every 2 s.
static void restartBrokenSunshine(void) {
  static double lastLook, restarted[3];
  static int unanswered;
  static NSString *lastSaid;
  scanSunshineLog(gSunshineLog);
  if (!gBrokenWhy) {
    lastSaid = nil;
    return;
  }
  double now = CFAbsoluteTimeGetCurrent();
  if (now - lastLook < 10) return;  // asking Sunshine can take seconds
  lastLook = now;
  NSString *bundle = nil;
  if (!sunshineProcesses(&bundle).count) return;
  NSString *wait = nil;
  if (![[bundle stringByStandardizingPath] isEqual:sunshineApp()]) wait = [NSString stringWithFormat:@"it runs from %@, not %@. Restart Sunshine yourself.", bundle, sunshineApp()];
  // A restart that does not help must not become a loop.
  else if (restarted[0] && now - restarted[0] < 3600) wait = @"it was restarted for this three times within an hour. Restart Sunshine yourself.";
  else if (restarted[2] && now - restarted[2] < 60) wait = @"it was restarted for this less than a minute ago";
  else wait = sunshineBusy(&unanswered);
  if (wait) {
    if (![wait isEqual:lastSaid]) logmsg(@"Sunshine is broken (%@) but %@; not restarting it yet", gBrokenWhy, wait);
    lastSaid = wait;
    return;
  }
  logmsg(@"Sunshine is broken (%@) and nobody is connected; restarting Sunshine", gBrokenWhy);
  restarted[0] = restarted[1];
  restarted[1] = restarted[2];
  restarted[2] = now;
  lastSaid = nil;
  relaunchSunshine();
  gScanDone = gScanFile;
  forgetSunshineLog();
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
  if (gOnDemand || newest > gCreated) return;
  static int unanswered;
  NSString *why = sunshineBusy(&unanswered);
  if (why) {
    logmsg(@"Sunshine predates the virtual display but %@; will retry the restart in 30s", why);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      restartSunshineIfStale();
    });
    return;
  }
  unanswered = 0;
  // Only ever relaunch the app at the expected location, never a path taken
  // from whatever process happens to match.
  if (![[bundle stringByStandardizingPath] isEqual:sunshineApp()]) {
    logmsg(@"Sunshine predates the virtual display but runs from %@, not %@; not restarting it. Restart Sunshine yourself.", bundle, sunshineApp());
    return;
  }
  logmsg(@"Sunshine (pids %@) started before the virtual display existed and cannot capture it; restarting Sunshine", procs.allKeys);
  relaunchSunshine();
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

  gOnDemand = onDemandConfigured();
  if (gOnDemand) logmsg(@"on-demand mode: the virtual display is created when a session starts");
  else if (!createDisplay()) return 1;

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
  __block int tick = 0, lidOpenTicks = 0;
  dispatch_source_set_event_handler(idle, ^{
    // macOS turns the built-in panel on by itself when the lid opens. If a
    // session had disabled it before the lid closed, it may not; do it then.
    if (gPanelLeftOff && !gActive && !gReapplyScheduled && !lidClosed() && !CGDisplayIsAsleep(CGMainDisplayID())) {
      if (!physicalMissing()) {
        gPanelLeftOff = NO;
        lidOpenTicks = 0;
      } else if (++lidOpenTicks >= 2) {
        lidOpenTicks = 0;
        logmsg(@"lid is open but the built-in display is still off; turning it on");
        parkLayout();
      }
    } else {
      lidOpenTicks = 0;
    }
    // The other way round: the panel is on under a closed lid. Turning it off
    // is a display change, which parks the layout again a second later.
    if (!gReapplyScheduled) turnPanelOffUnderClosedLid();
    restartBrokenSunshine();
    if (gActive || !gVirtualID || gReapplyScheduled || CGDisplayIsAsleep(CGMainDisplayID())) return;
    BOOL loose = currentPhysical().count && CGDisplayMirrorsDisplay(gVirtualID) == kCGNullDirectDisplay;
    // What this process believes about the displays can be out of date. Every
    // 30 s ask a fresh process, which always gets the current arrangement.
    if (!loose && ++tick % 15 == 0) loose = runTool(selfPath(), @[@"parked-check"]) == 3;
    if (loose) {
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

  // The AppKit event loop, not a bare CFRunLoop: display reconfiguration
  // callbacks are only delivered while it runs. With CFRunLoopRun() a lid or
  // cable change went unnoticed and the virtual display could be left as a
  // visible extended display.
  [NSApp run];
  return 0;
}

// Exit 3 when our virtual display is online, awake, not mirrored and there is
// a real display beside it, i.e. it is visible as an extra screen.
static int cmdParkedCheck(void) {
  CGDirectDisplayID ours = 0;
  int others = 0;
  for (NSNumber *n in onlineDisplays()) {
    if (isOurVirtual(n.unsignedIntValue)) ours = n.unsignedIntValue;
    else others++;
  }
  if (!ours || !others || CGDisplayIsAsleep(CGMainDisplayID())) return 0;
  if (CGDisplayMirrorsDisplay(ours) != kCGNullDirectDisplay) return 0;
  // A display that other displays mirror (a session, or a mirror set whose
  // primary is ours) is not "loose" either.
  for (NSNumber *n in onlineDisplays()) {
    if (CGDisplayMirrorsDisplay(n.unsignedIntValue) == ours) return 0;
  }
  return 3;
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
  if (![s[@"active"] boolValue] && [s[@"on_demand"] boolValue]) {
    printf("daemon pid=%d on-demand, no display (no session)\n", pid);
    return 0;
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
  NSArray *online = onlineDisplays();
  for (NSNumber *n in savedIDs(@"physical")) {
    if (![online containsObject:n] && !offBecauseLidClosed(n)) return YES;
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

static NSString *agentPath(void);

// "always" keeps a hidden display around (works with every Sunshine);
// "on-demand" creates it per session (needs a ScreenCaptureKit Sunshine).
static int cmdMode(NSString *want, BOOL force) {
  if (!want) {
    printf("%s\n", onDemandConfigured() ? "on-demand" : "always");
    return 0;
  }
  if (![want isEqual:@"always"] && ![want isEqual:@"on-demand"]) return 2;
  if (sessionActive()) {
    fprintf(stderr, "vdisplay: a session is active; change the mode after it ends\n");
    return 1;
  }
  if ([want isEqual:@"on-demand"] && !force) {
    NSString *v = [NSDictionary dictionaryWithContentsOfFile:[sunshineApp() stringByAppendingPathComponent:@"Contents/Info.plist"]][@"CFBundleShortVersionString"];
    NSArray<NSString *> *parts = [v componentsSeparatedByString:@"."];
    long stamp = parts.count >= 2 ? parts[0].integerValue * 10000 + parts[1].integerValue : 0;
    if (stamp < 20261111) {
      fprintf(stderr, "vdisplay: Sunshine %s captures with AVFoundation and cannot show a display created after it started.\n"
                      "on-demand needs a Sunshine build from 2026-11-11 or later (ScreenCaptureKit). Use --force to set it anyway.\n", v.UTF8String ?: "(not found)");
      return 1;
    }
  }
  [[NSFileManager defaultManager] createDirectoryAtPath:stateDir() withIntermediateDirectories:YES attributes:nil error:nil];
  [want writeToFile:modePath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
  BOOL agent = [[NSFileManager defaultManager] fileExistsAtPath:agentPath()];
  cmdStop();
  for (int i = 0; i < 100 && !daemonPid(); i++) usleep(100000);
  if (!daemonPid() && !agent) ensureDaemon(defaultSunshineLog(), NULL);
  printf("mode: %s\n", want.UTF8String);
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

// ---- setup and doctor ----------------------------------------------------------
//
// Their output is for the person installing the tool, so it is in Korean like
// the README.

static NSMutableArray<NSString *> *gAdvice;

static void report(BOOL ok, NSString *fmt, ...) NS_FORMAT_FUNCTION(2, 3);
static void report(BOOL ok, NSString *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
  va_end(ap);
  printf("[%s] %s\n", ok ? "정상" : "문제", msg.UTF8String);
}
static void advise(NSString *what) {
  if (!gAdvice) gAdvice = [NSMutableArray array];
  if (![gAdvice containsObject:what]) [gAdvice addObject:what];
}

static NSString *sunshineConfigDir(void) {
  return [NSHomeDirectory() stringByAppendingPathComponent:@".config/sunshine"];
}

static NSArray<NSDictionary *> *wantedApps(void) {
  NSString *exe = [selfPath() stringByResolvingSymlinksInPath];
  NSMutableArray *a = [NSMutableArray array];
  for (NSArray<NSString *> *e in @[@[@"Virtual Display", @"", @"virtual-display.png"], @[@"Virtual Display 1.5x", @" --scale 1.5", @"virtual-display-1.5x.png"],
                                   @[@"Virtual Display 2x", @" --scale 2", @"virtual-display-2x.png"]]) {
    [a addObject:@{
      @"name": e[0],
      @"image-path": [sunshineConfigDir() stringByAppendingPathComponent:e[2]],
      @"prep-cmd": @[@{@"do": [NSString stringWithFormat:@"%@ up%@", exe, e[1]], @"undo": [exe stringByAppendingString:@" down"]}],
      @"cmd": [exe stringByAppendingString:@" wait"],
      @"auto-detach": @NO,
      @"wait-all": @NO,
      // 0: Sunshine stops "vdisplay wait" at once. With a timeout it waits a
      // second or two for it, and that wait is when its clean-up can run twice.
      @"exit-timeout": @0,
    }];
  }
  return a;
}

// Checks everything a working setup needs and prints what to do about each
// thing that is off. Changes nothing. Returns the number of problems.
static int cmdDoctor(void) {
  int problems = 0;
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *exe = [selfPath() stringByResolvingSymlinksInPath];

  // Sunshine itself
  NSString *app = sunshineApp();
  NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[app stringByAppendingPathComponent:@"Contents/Info.plist"]];
  if (info) {
    report(YES, @"Sunshine이 설치되어 있습니다: %@ (버전 %@)", app, info[@"CFBundleShortVersionString"] ?: @"알 수 없음");
  } else {
    problems++;
    report(NO, @"Sunshine이 %@에 없습니다.", app);
    advise(@"Sunshine을 /Applications에 설치하고 한 번 실행합니다(https://github.com/LizardByte/Sunshine/releases).");
  }
  NSDictionary<NSNumber *, NSNumber *> *procs = sunshineProcesses(NULL);
  double sunshineStart = 0;
  for (NSNumber *t in procs.allValues) sunshineStart = MAX(sunshineStart, t.doubleValue);
  NSString *log = liveSunshineLog(defaultSunshineLog());
  if (!procs.count) {
    problems++;
    report(NO, @"Sunshine이 실행 중이 아닙니다.");
    if (info) advise(@"Sunshine을 실행합니다: open -g /Applications/Sunshine.app");
  } else {
    report(YES, @"Sunshine이 실행 중입니다 (pid %@).", [[procs.allKeys valueForKey:@"stringValue"] componentsJoinedByString:@", "]);
    int state = sunshineServerState();
    if (state < 0) {
      problems++;
      report(NO, @"Sunshine이 응답하지 않습니다(serverinfo 요청에 5초 안에 답이 없음).");
      advise(@"접속 중인 기기가 없으면 Sunshine을 다시 시작합니다. 막 시작한 직후라면 10초 뒤에 다시 점검합니다.");
    } else {
      report(YES, @"Sunshine이 응답합니다 (%@).", state ? @"실행 중인 앱 없음" : @"앱 실행 중");
    }
    NSString *text = [NSString stringWithContentsOfFile:log encoding:NSUTF8StringEncoding error:nil] ?: [NSString stringWithContentsOfFile:log encoding:NSISOLatin1StringEncoding error:nil];
    if (!text) {
      problems++;
      report(NO, @"Sunshine 로그를 읽을 수 없습니다: %@", log);
    } else if ([text containsString:@"No screen capture permission"]) {
      problems++;
      report(NO, @"Sunshine에 화면 녹화 권한이 없습니다(로그에 \"No screen capture permission\").");
      advise(@"시스템 설정 > 개인정보 보호 및 보안 > 화면 및 시스템 오디오 녹화에서 Sunshine을 켠 뒤 Sunshine을 다시 시작합니다. 설정 화면 열기: open \"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture\"");
    } else {
      int fatal = 0;
      for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if ([line containsString:@"]: Fatal: "]) fatal++;
      }
      BOOL undoSeen = NO;
      NSString *broken = nil;
      for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        broken = broken ?: sunshineBrokenLine(line, exe, &undoSeen);
      }
      if (broken) {
        problems++;
        report(NO, @"Sunshine이 종료 처리를 두 번 겹쳐 실행해서 새 접속을 받지 못하는 상태입니다(로그에 \"Property tree is empty\" 또는 같은 undo 명령 두 번).");
        advise(@"접속 중인 기기가 없으면 상주 프로세스가 Sunshine을 스스로 다시 시작합니다. 1분 뒤에도 그대로면 Sunshine을 직접 다시 시작합니다.");
      }
      if (fatal) {
        problems++;
        report(NO, @"Sunshine 로그에 Fatal 줄이 %d개 있습니다: %@", fatal, log);
        advise(@"Sunshine 로그의 Fatal 줄을 확인합니다. 접속 중인 기기가 없으면 Sunshine을 다시 시작해 봅니다.");
      } else {
        report(YES, @"Sunshine 로그에 화면 녹화 권한 오류와 Fatal 줄이 없습니다 (%@).", log.lastPathComponent);
      }
    }
  }

  // Our daemon and its launch agent
  NSDictionary *agent = [NSDictionary dictionaryWithContentsOfFile:agentPath()];
  NSString *agentExe = [agent[@"ProgramArguments"] firstObject];
  if (!agent) {
    problems++;
    report(NO, @"로그인 때 상주 프로세스를 띄우는 등록이 없습니다.");
    advise(@"설치를 실행합니다: vdisplay setup");
  } else if (![agentExe isEqual:exe]) {
    problems++;
    report(NO, @"상주 프로세스 등록이 다른 실행 파일을 가리킵니다: %@ (지금 실행한 파일은 %@)", agentExe, exe);
    advise(@"쓰려는 실행 파일로 설치를 다시 실행합니다: vdisplay setup");
  } else {
    report(YES, @"상주 프로세스가 로그인 때 뜨도록 등록되어 있습니다.");
  }
  NSDictionary *state = readJSON(statePath());
  pid_t daemon = daemonPid();
  if (!daemon) {
    problems++;
    report(NO, @"상주 프로세스가 실행 중이 아닙니다.");
    advise(@"설치를 실행합니다: vdisplay setup (그래도 안 뜨면 ~/Library/Logs/sunshine-vdisplay.log를 봅니다)");
  } else {
    report(YES, @"상주 프로세스가 실행 중입니다 (pid %d).", daemon);
    CGDirectDisplayID ours = 0;
    for (NSNumber *n in onlineDisplays()) {
      if (isOurVirtual(n.unsignedIntValue)) ours = n.unsignedIntValue;
    }
    BOOL onDemand = [state[@"on_demand"] boolValue];
    if ([state[@"active"] boolValue]) {
      report(YES, @"지금 접속 세션이 열려 있습니다 (%@).", state[@"requested"] ?: @"");
    } else if (!ours && onDemand) {
      report(YES, @"가상 디스플레이는 접속할 때만 만드는 설정이고, 지금은 없습니다.");
    } else if (!ours) {
      problems++;
      report(NO, @"가상 디스플레이가 보이지 않습니다.");
      advise(@"상주 프로세스를 다시 시작합니다: vdisplay stop (등록되어 있으면 저절로 다시 뜹니다)");
    } else if (cmdParkedCheck() == 3) {
      problems++;
      report(NO, @"가상 디스플레이가 숨겨지지 않고 확장 화면으로 나와 있습니다.");
      advise(@"30초 안에 저절로 다시 숨겨집니다. 그대로면 상주 프로세스를 다시 시작합니다: vdisplay stop");
    } else {
      report(YES, @"가상 디스플레이(ID %u)가 실제 화면의 미러로 숨겨져 있습니다.", ours);
    }
    if (ours && !onDemand && sunshineStart > 0 && sunshineStart < [state[@"created"] doubleValue]) {
      problems++;
      report(NO, @"Sunshine이 가상 디스플레이보다 먼저 시작해서 그 화면을 송출하지 못합니다.");
      advise(@"접속 중인 기기가 없으면 상주 프로세스가 30초 안에 Sunshine을 다시 시작합니다. 접속 중이면 접속을 끝낸 뒤 다시 점검합니다.");
    }
  }

  // Sunshine app entries
  NSString *appsPath = [sunshineConfigDir() stringByAppendingPathComponent:@"apps.json"];
  NSDictionary *apps = readJSON(appsPath);
  if (!apps) {
    problems++;
    report(NO, @"%@을 읽을 수 없습니다.", appsPath);
    advise(@"Sunshine을 한 번 실행해 설정 파일이 만들어지게 한 뒤 설치를 실행합니다: vdisplay setup");
  } else {
    NSMutableArray *have = [NSMutableArray array], *missing = [NSMutableArray array], *foreign = [NSMutableArray array];
    for (NSDictionary *want in wantedApps()) {
      NSDictionary *found = nil;
      for (NSDictionary *a in apps[@"apps"]) {
        if ([a isKindOfClass:[NSDictionary class]] && [a[@"name"] isEqual:want[@"name"]]) found = a;
      }
      NSString *doCmd = [found[@"prep-cmd"] isKindOfClass:[NSArray class]] ? [[found[@"prep-cmd"] firstObject] objectForKey:@"do"] : nil;
      if (!found) [missing addObject:want[@"name"]];
      else if (![doCmd hasPrefix:[exe stringByAppendingString:@" up"]]) [foreign addObject:want[@"name"]];
      else {
        [have addObject:want[@"name"]];
        NSString *img = found[@"image-path"];
        if (img.length && ![fm fileExistsAtPath:img]) {
          problems++;
          report(NO, @"\"%@\" 항목의 그림 파일이 없습니다: %@", want[@"name"], img);
          advise(@"설치를 실행하면 그림이 복사됩니다: vdisplay setup");
        }
      }
    }
    if (have.count) report(YES, @"Sunshine 앱 항목이 있습니다: %@", [have componentsJoinedByString:@", "]);
    if (missing.count) {
      problems++;
      report(NO, @"Sunshine 앱 항목이 없습니다: %@", [missing componentsJoinedByString:@", "]);
      advise(@"설치를 실행합니다: vdisplay setup");
    }
    if (foreign.count) {
      problems++;
      report(NO, @"이름은 같지만 이 실행 파일(%@)을 부르지 않는 항목이 있습니다: %@", exe, [foreign componentsJoinedByString:@", "]);
      advise(@"apps.json에서 그 항목의 명령 경로를 고치거나 항목을 지운 뒤 설치를 실행합니다: vdisplay setup");
    }
  }

  printf("\n");
  if (!problems) {
    printf("문제가 없습니다. Moonlight 앱 목록에서 \"Virtual Display\" 항목으로 접속하면 됩니다.\n");
    printf("처음이라면 Sunshine 웹 화면(https://localhost:47990)에서 관리자 계정을 만들고 Moonlight를 페어링해야 합니다.\n");
  } else {
    printf("다음에 할 일:\n");
    int i = 1;
    for (NSString *a in gAdvice) printf("%d. %s\n", i++, a.UTF8String);
  }
  return problems;
}

// Installs everything that needs no password: the launch agent, the cover
// images and the three Sunshine app entries. Existing entries with the same
// names are left alone. Then runs the checks.
static int cmdSetup(void) {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *exe = [selfPath() stringByResolvingSymlinksInPath];
  NSString *conf = sunshineConfigDir();
  NSString *appsPath = [conf stringByAppendingPathComponent:@"apps.json"];
  BOOL appsChanged = NO;

  if (sessionActive()) {
    printf("지금 접속 세션이 열려 있어서 설치를 하지 않았습니다. 접속을 끝낸 뒤 다시 실행하십시오.\n");
    return 1;
  }

  // Cover images: installed next to the binary by "make install", or in the
  // source tree when run from build/.
  NSString *bin = [exe stringByDeletingLastPathComponent];
  NSArray<NSString *> *sources = @[[[bin stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"share/sunshine-vdisplay"],
                                   [[bin stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"assets"]];
  if ([fm fileExistsAtPath:conf]) {
    for (NSDictionary *want in wantedApps()) {
      NSString *name = [want[@"image-path"] lastPathComponent], *dst = want[@"image-path"];
      for (NSString *dir in sources) {
        NSString *src = [dir stringByAppendingPathComponent:name];
        if (![fm fileExistsAtPath:src]) continue;
        if (![fm contentsEqualAtPath:src andPath:dst]) {
          [fm removeItemAtPath:dst error:nil];
          if ([fm copyItemAtPath:src toPath:dst error:nil]) printf("그림을 복사했습니다: %s\n", dst.UTF8String);
        }
        break;
      }
    }
  }

  // App entries
  NSData *raw = [NSData dataWithContentsOfFile:appsPath];
  NSMutableDictionary *apps = raw ? [NSJSONSerialization JSONObjectWithData:raw options:NSJSONReadingMutableContainers error:nil] : nil;
  if (![apps isKindOfClass:[NSMutableDictionary class]] || ![apps[@"apps"] isKindOfClass:[NSMutableArray class]]) {
    printf("%s을 읽을 수 없어 앱 항목은 넣지 않았습니다. Sunshine을 한 번 실행한 뒤 다시 실행하십시오.\n", appsPath.UTF8String);
  } else {
    NSMutableArray *list = apps[@"apps"];
    NSMutableArray *added = [NSMutableArray array];
    for (NSDictionary *want in wantedApps()) {
      BOOL exists = NO;
      for (NSDictionary *a in list) {
        if ([a isKindOfClass:[NSDictionary class]] && [a[@"name"] isEqual:want[@"name"]]) exists = YES;
      }
      if (exists) continue;
      [list addObject:want];
      [added addObject:want[@"name"]];
    }
    // Entries an earlier version of this tool wrote: only the one value that
    // version set, and only where the entry is still ours.
    NSMutableArray *updated = [NSMutableArray array];
    for (NSDictionary *want in wantedApps()) {
      for (NSMutableDictionary *a in list) {
        if (![a isKindOfClass:[NSMutableDictionary class]] || ![a[@"name"] isEqual:want[@"name"]] || ![a[@"cmd"] isEqual:want[@"cmd"]]) continue;
        if (![a[@"exit-timeout"] isEqual:@5]) continue;
        a[@"exit-timeout"] = want[@"exit-timeout"];
        [updated addObject:want[@"name"]];
      }
    }
    if (added.count || updated.count) {
      NSDateFormatter *df = [[NSDateFormatter alloc] init];
      df.dateFormat = @"yyyyMMdd-HHmmss";
      NSString *backup = [NSString stringWithFormat:@"%@.bak-%@", appsPath, [df stringFromDate:[NSDate date]]];
      NSData *out = [NSJSONSerialization dataWithJSONObject:apps options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys | NSJSONWritingWithoutEscapingSlashes error:nil];
      if (out && [fm copyItemAtPath:appsPath toPath:backup error:nil] && [out writeToFile:appsPath atomically:YES]) {
        appsChanged = YES;
        if (added.count) printf("Sunshine 앱 항목을 넣었습니다: %s\n", [added componentsJoinedByString:@", "].UTF8String);
        if (updated.count) printf("Sunshine 앱 항목의 종료 대기 시간(exit-timeout)을 0으로 고쳤습니다: %s\n", [updated componentsJoinedByString:@", "].UTF8String);
        printf("바꾸기 전 파일: %s\n", backup.UTF8String);
      } else {
        printf("앱 항목을 쓰지 못했습니다: %s\n", appsPath.UTF8String);
      }
    } else {
      printf("Sunshine 앱 항목은 이미 있어서 그대로 두었습니다.\n");
    }
  }

  // Launch agent and daemon. Re-registering restarts the daemon, and the new
  // daemon restarts Sunshine once (when nobody is connected), which also makes
  // Sunshine read the new app entries.
  NSDictionary *agent = [NSDictionary dictionaryWithContentsOfFile:agentPath()];
  BOOL daemonRestarted = NO;
  if (![[agent[@"ProgramArguments"] firstObject] isEqual:exe] || !daemonPid()) {
    cmdInstallAgent();
    daemonRestarted = YES;
    for (int i = 0; i < 100 && !daemonPid(); i++) usleep(100000);
  } else {
    printf("상주 프로세스는 이미 등록되어 실행 중이라 그대로 두었습니다.\n");
  }
  if (appsChanged && !daemonRestarted && sunshineProcesses(NULL).count) {
    if (sunshineIdle(defaultSunshineLog()) && sunshineServerState() == 1) {
      printf("새 앱 항목을 읽도록 Sunshine을 다시 시작합니다.\n");
      relaunchSunshine();
    } else {
      printf("접속 중인 기기가 있어 Sunshine을 다시 시작하지 않았습니다. 새 앱 항목은 Sunshine을 다시 시작한 뒤에 보입니다.\n");
    }
  }
  if (daemonRestarted || appsChanged) {
    printf("Sunshine이 다시 뜨기를 기다립니다...\n");
    sleep(8);
    for (int i = 0; i < 20 && sunshineProcesses(NULL).count && sunshineServerState() < 0; i++) sleep(1);
  }
  printf("\n점검 결과:\n");
  return cmdDoctor() ? 1 : 0;
}

static void usage(void) {
  fprintf(stderr,
          "usage: vdisplay up [--width W --height H --fps F] [--privacy black|disable|none] [--scale auto|1|2|N.N]\n"
          "                   [--no-watch] [--grace SEC] [--connect-timeout SEC] [--sunshine-log PATH]\n"
          "       vdisplay wait | down | status | list | restore | stop\n"
          "       vdisplay setup | doctor\n"
          "       vdisplay mode [always|on-demand [--force]]\n"
          "       vdisplay install-agent | uninstall-agent\n"
          "W, H and F default to SUNSHINE_CLIENT_WIDTH, SUNSHINE_CLIENT_HEIGHT and SUNSHINE_CLIENT_FPS.\n"
          "--scale takes a magnification from 1 to 3; a fraction such as 1.5 renders a W/1.5 x H/1.5 workspace at 2x pixels.\n"
          "Defaults for the other options can be set with VDISPLAY_PRIVACY, VDISPLAY_SCALE and VDISPLAY_GRACE.\n");
}

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    setvbuf(stdout, NULL, _IOLBF, 0);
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
    NSString *sunshineLog = defaultSunshineLog();

    int first = [cmd isEqual:@"guard"] ? 3 : ([cmd isEqual:@"setmode"] || [cmd isEqual:@"mode"]) ? argc : 2;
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
    if ([cmd isEqual:@"parked-check"]) return cmdParkedCheck();
    if ([cmd isEqual:@"list"]) return cmdList();
    if ([cmd isEqual:@"restore"]) return cmdRestore(sunshineLog);
    if ([cmd isEqual:@"mode"]) {
      int rc = cmdMode(argc > 2 ? @(argv[2]) : nil, argc > 3 && !strcmp(argv[3], "--force"));
      if (rc == 2) usage();
      return rc;
    }
    if ([cmd isEqual:@"setup"]) return cmdSetup();
    if ([cmd isEqual:@"doctor"]) return cmdDoctor() ? 1 : 0;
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
