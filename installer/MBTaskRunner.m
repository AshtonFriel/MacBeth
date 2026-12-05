#import "MBTaskRunner.h"
#import <signal.h>
#import <sys/ioctl.h>
#import <unistd.h>
#import <util.h>

@interface MBTaskRunner ()
@property (nonatomic, strong) NSTask *task;
@property (nonatomic, strong) NSFileHandle *readHandle;
@property (nonatomic, strong) NSFileHandle *ptyWriteHandle;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, strong) id<NSObject> sleepAssertion;
@end

@implementation MBTaskRunner

- (BOOL)isRunning {
    return self.task != nil && self.task.isRunning;
}

- (BOOL)hasInteractiveInput {
    return self.ptyWriteHandle != nil && self.isRunning;
}

- (BOOL)launchExecutable:(NSString *)exePath
               arguments:(NSArray<NSString *> *)arguments
        workingDirectory:(NSString *)cwd
        extraEnvironment:(NSDictionary<NSString *, NSString *> *)extraEnv
                  usePTY:(BOOL)usePTY
                   error:(NSError **)error {
    if (self.isRunning) return NO;
    self.cancelled = NO;

    NSMutableDictionary<NSString *, NSString *> *env =
        [[[NSProcessInfo processInfo] environment] mutableCopy];
    NSString *curPath = env[@"PATH"] ?: @"/usr/bin:/bin:/usr/sbin:/sbin";
    if (![curPath containsString:@"/opt/homebrew/bin"]) {
        env[@"PATH"] = [@"/opt/homebrew/bin:/opt/homebrew/sbin:" stringByAppendingString:curPath];
    }
    env[@"TERM"] = usePTY ? @"xterm-256color" : @"dumb";
    env[@"PYTHONUNBUFFERED"] = @"1";
    if (extraEnv.count > 0) {
        [env addEntriesFromDictionary:extraEnv];
    }

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:exePath];
    task.arguments = arguments ?: @[];
    if (cwd.length > 0) {
        task.currentDirectoryURL = [NSURL fileURLWithPath:cwd];
    }
    task.environment = env;

    NSFileHandle *slaveHandle = nil;
    if (usePTY) {
        int masterFD = -1, slaveFD = -1;
        struct winsize ws = {.ws_row = 32, .ws_col = 120, .ws_xpixel = 0, .ws_ypixel = 0};
        if (openpty(&masterFD, &slaveFD, NULL, NULL, &ws) != 0) {
            if (error) {
                *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
            }
            return NO;
        }
        NSFileHandle *masterHandle = [[NSFileHandle alloc] initWithFileDescriptor:masterFD closeOnDealloc:YES];
        slaveHandle = [[NSFileHandle alloc] initWithFileDescriptor:slaveFD closeOnDealloc:YES];
        task.standardInput = slaveHandle;
        task.standardOutput = slaveHandle;
        task.standardError = slaveHandle;
        self.readHandle = masterHandle;
        self.ptyWriteHandle = masterHandle;
    } else {
        NSPipe *pipe = [NSPipe pipe];
        task.standardInput = [NSFileHandle fileHandleWithNullDevice];
        task.standardOutput = pipe;
        task.standardError = pipe;
        self.readHandle = pipe.fileHandleForReading;
        self.ptyWriteHandle = nil;
    }

    __weak typeof(self) weakSelf = self;
    self.readHandle.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = handle.availableData;
        if (data.length == 0) {
            handle.readabilityHandler = nil;
            return;
        }
        NSString *chunk = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!chunk) {
            chunk = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        }
        if (chunk.length > 0 && weakSelf.onOutputChunk) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (weakSelf.onOutputChunk) weakSelf.onOutputChunk(chunk);
            });
        }
    };

    task.terminationHandler = ^(NSTask *finished) {
        int status = finished.terminationStatus;
        dispatch_async(dispatch_get_main_queue(), ^{
            weakSelf.readHandle.readabilityHandler = nil;
            weakSelf.readHandle = nil;
            weakSelf.ptyWriteHandle = nil;
            weakSelf.task = nil;
            if (weakSelf.sleepAssertion) {
                [[NSProcessInfo processInfo] endActivity:weakSelf.sleepAssertion];
                weakSelf.sleepAssertion = nil;
            }
            if (weakSelf.onExit) {
                weakSelf.onExit(status, weakSelf.cancelled);
            }
        });
    };

    self.sleepAssertion = [[NSProcessInfo processInfo]
        beginActivityWithOptions:(NSActivityIdleSystemSleepDisabled | NSActivityUserInitiated)
                          reason:@"MacBeth Installer operation in progress"];

    self.task = task;
    if (![task launchAndReturnError:error]) {
        self.readHandle.readabilityHandler = nil;
        self.readHandle = nil;
        self.ptyWriteHandle = nil;
        self.task = nil;
        if (self.sleepAssertion) {
            [[NSProcessInfo processInfo] endActivity:self.sleepAssertion];
            self.sleepAssertion = nil;
        }
        return NO;
    }

    if (slaveHandle) {
        [slaveHandle closeFile];
    }
    return YES;
}

- (void)sendInputLine:(NSString *)line {
    if (!self.ptyWriteHandle) return;
    NSString *payload = [(line ?: @"") stringByAppendingString:@"\n"];
    NSData *bytes = [payload dataUsingEncoding:NSUTF8StringEncoding];
    if (bytes.length > 0) {
        NSError *err = nil;
        [self.ptyWriteHandle writeData:bytes error:&err];
    }
}

- (void)stop {
    if (!self.task || !self.task.isRunning) return;
    self.cancelled = YES;
    pid_t pid = self.task.processIdentifier;
    [self.task terminate];
    if (pid > 0) {
        NSTask *killer = [[NSTask alloc] init];
        killer.executableURL = [NSURL fileURLWithPath:@"/usr/bin/pkill"];
        killer.arguments = @[@"-TERM", @"-P", [NSString stringWithFormat:@"%d", pid]];
        killer.standardOutput = [NSPipe pipe];
        killer.standardError = [NSPipe pipe];
        [killer launchAndReturnError:nil];
    }
}

@end
