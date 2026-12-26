/*
 * How vdisplay.m reads Sunshine's log for the signs that Sunshine broke
 * itself (see "A Sunshine that broke itself" there). The log lines are made up
 * here after the ones Sunshine 2026.1226.45032 wrote when it happened; no
 * Sunshine is started, stopped or asked anything.
 *
 *   make test
 */
#define main vdisplay_main
#include "../src/vdisplay.m"
#undef main
#include <pwd.h>

static int gCase, gFailed;
static NSString *gExe;

static void scene(NSString *name) {
  printf("%d. %s\n", ++gCase, name.UTF8String);
  forgetSunshineLog();
  gScanDone = nil;
  gActive = NO;
}
static void check(BOOL ok, NSString *what) {
  printf("   %s %s\n", ok ? "ok  " : "FAIL", what.UTF8String);
  if (!ok) gFailed++;
}
static NSString *at(int second, NSString *rest) {
  return [NSString stringWithFormat:@"[2026-12-26 23:35:%02d.118]: %@\n", second, rest];
}
static NSString *doCmd(int s) {
  return at(s, [NSString stringWithFormat:@"Info: Executing Do Cmd: [%@ up --scale 1.5]", gExe]);
}
static NSString *undoCmd(int s) {
  return at(s, [NSString stringWithFormat:@"Info: Executing Undo Cmd: [%@ down]", gExe]);
}
static NSString *session(int s) {
  return [@[doCmd(s), at(s + 3, @"Info: CLIENT CONNECTED"), at(s + 5, @"Info: CLIENT DISCONNECTED"),
            at(s + 6, @"Info: Successfully requested the app to exit. Waiting up to 5 seconds for it to close."),
            at(s + 8, @"Info: All app processes have successfully exited."), undoCmd(s + 8)] componentsJoinedByString:@""];
}
static void feed(NSString *text) {
  scanSunshineBytes([text dataUsingEncoding:NSUTF8StringEncoding], gExe);
}
static void put(NSString *text, NSString *path) {
  [text writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil];
}

int main(void) {
  @autoreleasepool {
    // The tool's log lines go under the home directory: never the real one.
    const char *home = getenv("CFFIXED_USER_HOME");
    struct passwd *pw = getpwuid(getuid());
    NSString *real = pw && pw->pw_dir ? @(pw->pw_dir).stringByResolvingSymlinksInPath : nil;
    NSString *used = NSHomeDirectory().stringByResolvingSymlinksInPath;
    if (!home || !real || ![used isEqualToString:@(home).stringByResolvingSymlinksInPath] || [used isEqualToString:real]) {
      fprintf(stderr, "run through 'make test': CFFIXED_USER_HOME must point at a scratch directory\n");
      return 2;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs"] withIntermediateDirectories:YES attributes:nil error:nil];
    freopen("/dev/null", "w", stderr);  // the tool's own log lines
    gExe = [selfPath() stringByResolvingSymlinksInPath];

    scene(@"sessions that each end with one clean-up: nothing is wrong");
    feed(session(0));
    feed(session(20));
    feed(session(40));
    check(!gBrokenWhy, @"three sessions in a row are not a sign");

    scene(@"the clean-up runs twice after one session, as on 2026-12-26 23:35");
    feed(doCmd(0));
    feed(at(28, @"Info: CLIENT DISCONNECTED"));
    feed(at(31, @"Info: Successfully requested the app to exit. Waiting up to 5 seconds for it to close."));
    feed(at(31, @"Info: App exited with code [15]"));
    feed(undoCmd(31));
    check(!gBrokenWhy, @"the first clean-up is the normal one");
    feed(at(32, @"Info: All app processes have successfully exited."));
    feed(undoCmd(32));
    check([gBrokenWhy containsString:@"twice"], @"the second one is the sign");

    scene(@"a launch request fails with \"Property tree is empty\"");
    feed(at(20, @"Info: Display device configuration is disabled. Reverting any active display device configuration."));
    check(!gBrokenWhy, @"not yet");
    feed(at(20, @"Error: Property tree is empty. Probably, control flow got interrupted by an unexpected C++ exception. This is a bug in Sunshine. "
                @"Moonlight-qt will report Malformed XML (missing root element)."));
    check([gBrokenWhy containsString:@"Property tree is empty"], @"that line is the sign");

    scene(@"the same words inside other lines do not count");
    feed(at(1, @"Info: Client name [Error: Property tree is empty.]"));
    feed(at(2, @"Warning: Property tree is empty."));
    feed(@"Error: Property tree is empty.\n");
    feed(at(3, [NSString stringWithFormat:@"Info: something else Executing Undo Cmd: [%@ down]", gExe]));
    feed(at(4, [NSString stringWithFormat:@"Info: something else Executing Undo Cmd: [%@ down]", gExe]));
    check(!gBrokenWhy, @"only whole lines in Sunshine's own format");

    scene(@"other apps' undo commands are none of our business");
    feed(at(1, @"Info: Executing Undo Cmd: [open steam://close/bigpicture]"));
    feed(at(9, @"Info: Executing Undo Cmd: [open steam://close/bigpicture]"));
    feed(at(10, [NSString stringWithFormat:@"Info: Executing Undo Cmd: [%@ downtown]", gExe]));
    feed(at(11, [NSString stringWithFormat:@"Info: Executing Undo Cmd: [%@ downtown]", gExe]));
    check(!gBrokenWhy, @"an app with an undo command and no do command is not a sign");

    scene(@"the bytes a broken Sunshine writes, and lines that arrive in pieces");
    NSMutableData *log = [NSMutableData data];
    [log appendData:[[@[doCmd(0), undoCmd(31), undoCmd(32)] componentsJoinedByString:@""] dataUsingEncoding:NSUTF8StringEncoding]];
    [log appendData:[@"[2026-12-26 23:35:32.984]: Info: Executing Undo Cmd: [" dataUsingEncoding:NSUTF8StringEncoding]];
    const unsigned char junk[] = {0xff, 0xfe, 0x00, '=', 't', 0xc3, ']', '\n'};
    [log appendBytes:junk length:sizeof(junk)];
    for (NSUInteger i = 0; i < log.length; i += 7) {
      scanSunshineBytes([log subdataWithRange:NSMakeRange(i, MIN(7, log.length - i))], gExe);
    }
    check([gBrokenWhy containsString:@"twice"], @"found although every line came in 7-byte pieces");
    check(gScanRest.length == 0, @"nothing is left over after the last whole line");

    scene(@"reading the file: only what is new, and a new file starts over");
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"sunshine.log"];
    NSString *path2 = [NSTemporaryDirectory() stringByAppendingPathComponent:@"sunshine-new.log"];
    put(session(0), path);
    scanSunshineLog(path);
    check(!gBrokenWhy && gScanOffset == [session(0) lengthOfBytesUsingEncoding:NSUTF8StringEncoding], @"read to the end, nothing wrong");
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
    [h seekToEndOfFile];
    [h writeData:[undoCmd(40) dataUsingEncoding:NSUTF8StringEncoding]];
    [h closeFile];
    scanSunshineLog(path);
    check([gBrokenWhy containsString:@"twice"], @"a second clean-up appended later is found, with the first one remembered");
    NSNumber *old = gScanFile;
    put(session(0), path2);
    scanSunshineLog(path2);
    check(!gBrokenWhy && gScanFile && ![gScanFile isEqual:old], @"the log of a newly started Sunshine clears the sign");

    scene(@"the log of the Sunshine that was just restarted is not read again");
    scanSunshineLog(path);
    check(gBrokenWhy != nil, @"broken");
    gScanDone = gScanFile;
    forgetSunshineLog();
    scanSunshineLog(path);
    check(!gBrokenWhy, @"after the restart the same file says nothing");
    scanSunshineLog(path2);
    check(!gBrokenWhy && gScanOffset > 0, @"the new Sunshine's log is read");

    scene(@"Sunshine is never restarted under a client");
    int unanswered = 0;
    gSunshineLog = path;
    gActive = YES;
    check([sunshineBusy(&unanswered) isEqual:@"a session is active"], @"not while a session of ours is active");
    gActive = NO;
    put([@[doCmd(0), at(3, @"Info: CLIENT CONNECTED"), undoCmd(31), undoCmd(32)] componentsJoinedByString:@""], path);
    check([sunshineBusy(&unanswered) isEqual:@"its log shows a connected client"], @"not while its log shows a connected client");

    scene(@"the app entries");
    for (NSDictionary *a in wantedApps()) {
      check([a[@"exit-timeout"] isEqual:@0] && [a[@"cmd"] hasSuffix:@" wait"] && [[a[@"prep-cmd"] firstObject][@"undo"] hasSuffix:@" down"],
            [NSString stringWithFormat:@"%@: stopped at once, one undo command", a[@"name"]]);
    }

    printf("\n%d cases, %d failed checks\n", gCase, gFailed);
    return gFailed ? 1 : 0;
  }
}
