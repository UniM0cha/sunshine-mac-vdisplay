/*
 * Lid and built-in display rules of vdisplay.m, run against fake displays.
 * No real display is touched: every display call the rules make is replaced
 * below, and the state files go to the directory in CFFIXED_USER_HOME.
 *
 *   make test
 */
#define main vdisplay_main
#define CGGetOnlineDisplayList t_CGGetOnlineDisplayList
#define CGDisplayIsBuiltin t_CGDisplayIsBuiltin
#define CGDisplayVendorNumber t_CGDisplayVendorNumber
#define CGDisplayModelNumber t_CGDisplayModelNumber
#define CGMainDisplayID t_CGMainDisplayID
#define CGDisplayIsAsleep t_CGDisplayIsAsleep
#define CGDisplayCopyDisplayMode t_CGDisplayCopyDisplayMode
#define CGBeginDisplayConfiguration t_CGBeginDisplayConfiguration
#define CGConfigureDisplayMirrorOfDisplay t_CGConfigureDisplayMirrorOfDisplay
#define CGConfigureDisplayOrigin t_CGConfigureDisplayOrigin
#define CGConfigureDisplayWithDisplayMode t_CGConfigureDisplayWithDisplayMode
#define CGCompleteDisplayConfiguration t_CGCompleteDisplayConfiguration
#define CGCancelDisplayConfiguration t_CGCancelDisplayConfiguration
#define CGDisplayRestoreColorSyncSettings t_CGDisplayRestoreColorSyncSettings
#define SLSBeginDisplayConfiguration t_SLSBeginDisplayConfiguration
#define SLSConfigureDisplayEnabled t_SLSConfigureDisplayEnabled
#define SLSCompleteDisplayConfiguration t_SLSCompleteDisplayConfiguration
#define IORegistryEntryFromPath t_IORegistryEntryFromPath
#define IORegistryEntryCreateCFProperty t_IORegistryEntryCreateCFProperty
#define IOObjectRelease t_IOObjectRelease
#define IOPMAssertionDeclareUserActivity t_IOPMAssertionDeclareUserActivity
#define sleep t_sleep
#define usleep t_usleep
#include "../src/vdisplay.m"
#undef main
#include <pwd.h>

// ---- Fake displays -------------------------------------------------------------

enum { kPanel = 1, kExternal = 3, kOurs = 7, kGone = 8 };

static BOOL fLid;  // the lid is closed
static NSMutableSet<NSNumber *> *fOnline, *fEnabled, *fDisabled;
static int fWakes;
static BOOL fPanelComesBack;  // "macOS" turns the panel on again as soon as it is turned off

CGError t_CGGetOnlineDisplayList(uint32_t max, CGDirectDisplayID *ids, uint32_t *count) {
  uint32_t n = 0;
  for (NSNumber *d in [fOnline.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
    if (n < max) ids[n++] = d.unsignedIntValue;
  }
  *count = n;
  return kCGErrorSuccess;
}
// Like the real one: an answer for a display that is online, -1 for any other ID.
boolean_t t_CGDisplayIsBuiltin(CGDirectDisplayID d) {
  return [fOnline containsObject:@(d)] ? d == kPanel : -1;
}
uint32_t t_CGDisplayVendorNumber(CGDirectDisplayID d) {
  return d == kOurs && [fOnline containsObject:@(d)] ? kVendorID : 0;
}
uint32_t t_CGDisplayModelNumber(CGDirectDisplayID d) {
  return d == kOurs && [fOnline containsObject:@(d)] ? kProductID : 0;
}
CGDirectDisplayID t_CGMainDisplayID(void) {
  for (NSNumber *d in @[@(kExternal), @(kPanel), @(kOurs)]) {
    if ([fOnline containsObject:d]) return d.unsignedIntValue;
  }
  return 0;
}
boolean_t t_CGDisplayIsAsleep(CGDirectDisplayID d) {
  return 0;
}
CGDisplayModeRef t_CGDisplayCopyDisplayMode(CGDirectDisplayID d) {
  return NULL;
}
CGError t_CGBeginDisplayConfiguration(CGDisplayConfigRef *c) {
  *c = (CGDisplayConfigRef) 1;
  return kCGErrorSuccess;
}
CGError t_CGConfigureDisplayMirrorOfDisplay(CGDisplayConfigRef c, CGDirectDisplayID d, CGDirectDisplayID m) {
  return kCGErrorSuccess;
}
CGError t_CGConfigureDisplayOrigin(CGDisplayConfigRef c, CGDirectDisplayID d, int32_t x, int32_t y) {
  return kCGErrorSuccess;
}
CGError t_CGConfigureDisplayWithDisplayMode(CGDisplayConfigRef c, CGDirectDisplayID d, CGDisplayModeRef m, CFDictionaryRef o) {
  return kCGErrorSuccess;
}
CGError t_CGCompleteDisplayConfiguration(CGDisplayConfigRef c, CGConfigureOption o) {
  return kCGErrorSuccess;
}
CGError t_CGCancelDisplayConfiguration(CGDisplayConfigRef c) {
  return kCGErrorSuccess;
}
void t_CGDisplayRestoreColorSyncSettings(void) {
}
CGError t_SLSBeginDisplayConfiguration(CGDisplayConfigRef *c) {
  *c = (CGDisplayConfigRef) 1;
  return kCGErrorSuccess;
}
CGError t_SLSConfigureDisplayEnabled(CGDisplayConfigRef c, CGDirectDisplayID d, bool on) {
  if (on) {
    [fEnabled addObject:@(d)];
    if (d != kGone) [fOnline addObject:@(d)];
  } else {
    [fDisabled addObject:@(d)];
    if (!fPanelComesBack) [fOnline removeObject:@(d)];
  }
  return kCGErrorSuccess;
}
CGError t_SLSCompleteDisplayConfiguration(CGDisplayConfigRef c, CGConfigureOption o, uint32_t x) {
  return kCGErrorSuccess;
}
io_registry_entry_t t_IORegistryEntryFromPath(mach_port_t p, const io_string_t path) {
  return 1;
}
CFTypeRef t_IORegistryEntryCreateCFProperty(io_registry_entry_t e, CFStringRef key, CFAllocatorRef a, IOOptionBits o) {
  return CFRetain(fLid ? kCFBooleanTrue : kCFBooleanFalse);
}
kern_return_t t_IOObjectRelease(io_object_t o) {
  return KERN_SUCCESS;
}
IOReturn t_IOPMAssertionDeclareUserActivity(CFStringRef name, IOPMUserActiveType type, IOPMAssertionID *a) {
  fWakes++;
  return kIOReturnSuccess;
}
unsigned int t_sleep(unsigned int s) {
  return 0;
}
int t_usleep(useconds_t u) {
  return 0;
}

// ---- Harness -------------------------------------------------------------------

static int gFailed, gCase;

static void check(BOOL ok, NSString *what) {
  if (!ok) gFailed++;
  printf("    %s %s\n", ok ? "ok  " : "FAIL", what.UTF8String);
}

// A fresh machine: which displays are on, what the last park saved, lid state.
static void scene(NSString *title, BOOL lid, NSArray *online, NSArray *savedPhysical, NSArray *savedBuiltin) {
  printf("%2d. %s\n", ++gCase, title.UTF8String);
  fLid = lid;
  fOnline = [NSMutableSet setWithArray:online];
  fEnabled = [NSMutableSet set];
  fDisabled = [NSMutableSet set];
  fWakes = 0;
  fPanelComesBack = NO;
  gActive = NO;
  gPanelLeftOff = NO;
  gPanelOffAt = 0;
  gPanelOffStrikes = 0;
  gReapplyScheduled = NO;
  gVirtualID = [online containsObject:@(kOurs)] ? kOurs : 0;
  gPhysical = [NSMutableArray array];
  gOrigins = [NSMutableDictionary dictionary];
  gState = [NSMutableDictionary dictionary];
  writeJSON(physicalPath(), @{@"physical": savedPhysical, @"builtin": savedBuiltin});
}

static NSSet *saved(NSString *key) {
  return [NSSet setWithArray:savedIDs(key)];
}
static NSSet *set(NSArray *a) {
  return [NSSet setWithArray:a];
}

int main(void) {
  @autoreleasepool {
    // Refuse to run against the real home directory: the cases overwrite physical.json.
    const char *home = getenv("CFFIXED_USER_HOME");
    struct passwd *pw = getpwuid(getuid());
    NSString *real = pw && pw->pw_dir ? @(pw->pw_dir).stringByResolvingSymlinksInPath : nil;
    NSString *used = NSHomeDirectory().stringByResolvingSymlinksInPath;
    if (!home || !real || ![used isEqualToString:@(home).stringByResolvingSymlinksInPath] || [used isEqualToString:real]) {
      fprintf(stderr, "run through 'make test': CFFIXED_USER_HOME must point at a scratch directory\n");
      return 2;
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs"]
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    freopen("/dev/null", "w", stderr);  // the tool's own log lines

    NSArray *P = @[@(kPanel)], *none = @[];

    scene(@"lid closed beside an external display, macOS turned the panel off: it stays off", YES, @[@(kExternal), @(kOurs)],
          @[@(kExternal), @(kPanel)], P);
    parkLayout();
    check(fEnabled.count == 0, @"nothing is turned on");
    check(gPanelLeftOff, @"the tool remembers that the panel is off");
    check(!physicalMissing(), @"'restore' and 'guard' see nothing missing");

    scene(@"the panel stays on record while it is off under the closed lid", YES, @[@(kExternal), @(kOurs)], @[@(kExternal), @(kPanel)], P);
    parkLayout();
    check([saved(@"physical") isEqualToSet:set(@[@(kExternal), @(kPanel)])], @"saved displays: external and panel");
    check([saved(@"builtin") isEqualToSet:set(P)], @"saved built-in: panel");

    scene(@"lid opened, the panel is still off: it is turned on", NO, @[@(kExternal), @(kOurs)], @[@(kExternal), @(kPanel)], P);
    check(physicalMissing(), @"the panel counts as missing");
    parkLayout();
    check([fEnabled isEqualToSet:set(P)], @"the panel is turned on");
    check(!physicalMissing() && !gPanelLeftOff, @"nothing missing afterwards");

    scene(@"lid open, a session left the external display disabled: it is turned on", NO, @[@(kPanel), @(kOurs)], @[@(kExternal), @(kPanel)],
          P);
    parkLayout();
    check([fEnabled isEqualToSet:set(@[@(kExternal)])], @"the external display is turned on");
    check(fDisabled.count == 0, @"nothing is turned off");

    scene(@"lid closed, an external display was left disabled: it is turned on, the panel is not", YES, @[@(kOurs)],
          @[@(kExternal), @(kPanel)], P);
    parkLayout();
    check([fEnabled isEqualToSet:set(@[@(kExternal)])], @"only the external display is turned on");

    scene(@"lid closed and no real display left: the displays are not woken", YES, @[@(kOurs)], @[@(kPanel)], P);
    parkLayout();
    check(fWakes == 0, @"no wake while the Mac is about to sleep");
    check(fEnabled.count == 0 && fDisabled.count == 0, @"nothing is turned on or off");

    scene(@"lid closed beside an external display: the displays are woken after parking", YES, @[@(kExternal), @(kOurs)],
          @[@(kExternal), @(kPanel)], P);
    parkLayout();
    check(fWakes == 1, @"one wake");

    scene(@"lid open, every display on: nothing changes", NO, @[@(kPanel), @(kExternal), @(kOurs)], @[@(kExternal), @(kPanel)], P);
    parkLayout();
    check(fEnabled.count == 0 && fDisabled.count == 0, @"nothing is turned on or off");
    check([saved(@"physical") isEqualToSet:set(@[@(kExternal), @(kPanel)])] && [saved(@"builtin") isEqualToSet:set(P)], @"saved lists match");

    scene(@"lid closed, a saved display no longer exists: it is not taken for the panel", YES, @[@(kExternal), @(kOurs)],
          @[@(kExternal), @(kPanel), @(kGone)], P);
    check(!offBecauseLidClosed(@(kGone)), @"a display that is gone is not 'off because the lid is closed'");
    check(offBecauseLidClosed(@(kPanel)), @"the panel still is");
    check(physicalMissing(), @"the gone display counts as missing, as before the lid fix");
    parkLayout();
    check(![saved(@"physical") containsObject:@(kGone)] && ![saved(@"builtin") containsObject:@(kGone)], @"it is dropped from the saved lists");
    check([saved(@"physical") containsObject:@(kPanel)], @"the panel is kept");
    check(!physicalMissing(), @"nothing missing afterwards");

    scene(@"lid closed beside an external display, the panel came back on: it is turned off", YES, @[@(kPanel), @(kExternal), @(kOurs)],
          @[@(kExternal)], none);
    check([panelOnUnderClosedLid() isEqual:@(kPanel)], @"the panel is found");
    parkLayout();
    check([fDisabled isEqualToSet:set(P)], @"only the panel is turned off");
    check(fEnabled.count == 0, @"and nothing turns it on again");
    check([saved(@"builtin") isEqualToSet:set(P)] && [saved(@"physical") containsObject:@(kPanel)], @"the panel is on record as built-in");
    check(gPanelLeftOff && !physicalMissing(), @"it counts as off because of the lid, not as missing");
    fLid = NO;
    parkLayout();
    check([fEnabled isEqualToSet:set(P)], @"lid opened afterwards: the panel is turned on");

    scene(@"lid closed, the panel is the only real display: it stays on", YES, @[@(kPanel), @(kOurs)], @[@(kPanel)], P);
    check(panelOnUnderClosedLid() == nil, @"no panel to turn off");
    parkLayout();
    check(fDisabled.count == 0, @"nothing is turned off");
    check(!turnPanelOffUnderClosedLid() && fDisabled.count == 0, @"the idle check leaves it on too");

    scene(@"lid open, panel and external display on: the panel stays on", NO, @[@(kPanel), @(kExternal), @(kOurs)],
          @[@(kExternal), @(kPanel)], P);
    check(!turnPanelOffUnderClosedLid() && fDisabled.count == 0, @"nothing is turned off");

    scene(@"lid closed, a session is running: the panel is left alone until it ends", YES, @[@(kPanel), @(kExternal), @(kOurs)],
          @[@(kExternal), @(kPanel)], P);
    gActive = YES;
    check(!turnPanelOffUnderClosedLid() && fDisabled.count == 0, @"nothing is turned off during the session");
    gActive = NO;
    check(turnPanelOffUnderClosedLid() && [fDisabled isEqualToSet:set(P)], @"it is turned off once the session is over");

    scene(@"macOS keeps turning the panel back on: the tool gives up until the lid opens", YES, @[@(kPanel), @(kExternal), @(kOurs)],
          @[@(kExternal), @(kPanel)], P);
    fPanelComesBack = YES;
    int tries = 0;
    for (int i = 0; i < 10; i++) {
      [fDisabled removeAllObjects];
      turnPanelOffUnderClosedLid();
      tries += (int) fDisabled.count;
    }
    check(tries == 3, [NSString stringWithFormat:@"three tries, then it stops (tried %d times)", tries]);
    fLid = NO;
    turnPanelOffUnderClosedLid();
    fLid = YES;
    [fDisabled removeAllObjects];
    turnPanelOffUnderClosedLid();
    check(fDisabled.count == 1, @"after the lid has been open it tries again");

    printf("\n%d cases, %d failed checks\n", gCase, gFailed);
    return gFailed ? 1 : 0;
  }
}
