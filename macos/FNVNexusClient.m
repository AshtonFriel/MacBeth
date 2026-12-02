#import "FNVNexusClient.h"

#import <stdio.h>
#import <sys/stat.h>
#import <unistd.h>

static NSString *const kFNVNexusErrorDomain = @"FNVNexusErrorDomain";
static NSString *const kFNVNexusAPIBase = @"https://api.nexusmods.com/v1";
static NSString *const kFNVNexusApplicationName = @"MacBeth";
static NSString *const kFNVNexusApplicationVersion = @"0.1";

typedef NS_ENUM(NSInteger, FNVNexusErrorCode) {
    FNVNexusErrorNetwork = 1,
    FNVNexusErrorCancelled = 2,
    FNVNexusErrorHTTP = 3,
    FNVNexusErrorParse = 4,
    FNVNexusErrorMissingKey = 5,
    FNVNexusErrorFileSystem = 6,
};

static NSError *FNVNexusError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:kFNVNexusErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"Unknown Nexus error"}];
}

static NSString *FNVNexusTrimmed(NSString *raw) {
    if (![raw isKindOfClass:NSString.class]) return @"";
    return [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSString *FNVNexusHeaderValue(NSDictionary *headers, NSString *name) {
    if (![headers isKindOfClass:NSDictionary.class]) return nil;
    for (id key in headers) {
        if (![key isKindOfClass:NSString.class]) continue;
        if ([(NSString *)key caseInsensitiveCompare:name] != NSOrderedSame) continue;
        id value = headers[key];
        if ([value isKindOfClass:NSString.class]) return value;
        return value ? [value description] : nil;
    }
    return nil;
}

static id FNVNexusJSONObject(NSData *data) {
    if (data.length == 0) return nil;
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
}

// Numeric version components: strips a leading v/V, splits on any non-digit run.
static NSArray<NSNumber *> *FNVNexusVersionComponents(NSString *raw) {
    NSString *text = FNVNexusTrimmed(raw);
    while (text.length > 0) {
        unichar first = [text characterAtIndex:0];
        if (first == 'v' || first == 'V') {
            text = [text substringFromIndex:1];
            continue;
        }
        break;
    }
    NSMutableArray<NSNumber *> *parts = [NSMutableArray array];
    NSMutableString *digits = [NSMutableString string];
    for (NSUInteger i = 0; i <= text.length; i++) {
        unichar c = i < text.length ? [text characterAtIndex:i] : 0;
        if (c >= '0' && c <= '9') {
            [digits appendFormat:@"%C", c];
            continue;
        }
        if (digits.length == 0) continue;
        [parts addObject:@(digits.longLongValue)];
        [digits setString:@""];
    }
    return parts;
}

static NSString *FNVNexusSanitizedFilename(NSString *raw) {
    NSString *leaf = FNVNexusTrimmed(raw).lastPathComponent;
    if (leaf.length == 0) return @"download";
    NSMutableString *out = [NSMutableString stringWithCapacity:leaf.length];
    NSCharacterSet *forbidden = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|"];
    for (NSUInteger i = 0; i < leaf.length; i++) {
        unichar c = [leaf characterAtIndex:i];
        if (c < 32 || [forbidden characterIsMember:c]) {
            [out appendString:@"_"];
        } else {
            [out appendString:[NSString stringWithCharacters:&c length:1]];
        }
    }
    NSString *clean = [out stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (clean.length == 0) return @"download";
    if ([clean hasPrefix:@"."]) clean = [@"file" stringByAppendingString:clean];
    return clean;
}

// Background URLSession delegate callbacks arrive off the main thread. CFRunLoopPerformBlock in
// common modes (rather than dispatch_async on the main queue) keeps UI updates flowing while
// -[NSApp runModalForWindow:] is spinning its own run loop: a main-queue block would only run
// once the modal session ended, which deadlocked the download panel.
static void FNVNexusRunOnMainRunLoop(dispatch_block_t block) {
    if (!block) return;
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, block);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

static NSString *FNVNexusTimestamp(void) {
    NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
    NSString *stamp = [formatter stringFromDate:NSDate.date];
    return stamp ?: @"";
}

static NSString *FNVNexusUniquePath(NSString *directory, NSString *filename) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *candidate = [directory stringByAppendingPathComponent:filename];
    if (![fm fileExistsAtPath:candidate]) return candidate;
    NSString *base = filename.stringByDeletingPathExtension;
    NSString *ext = filename.pathExtension;
    if (base.length == 0) base = filename;
    for (int suffix = 1; suffix < 10000; suffix++) {
        NSString *name = ext.length > 0
            ? [NSString stringWithFormat:@"%@-%d.%@", base, suffix, ext]
            : [NSString stringWithFormat:@"%@-%d", base, suffix];
        candidate = [directory stringByAppendingPathComponent:name];
        if (![fm fileExistsAtPath:candidate]) return candidate;
    }
    return [directory stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%@-%@", NSUUID.UUID.UUIDString, filename]];
}

#pragma mark - Models

@implementation FNVNxmLink
- (NSString *)description {
    return [NSString stringWithFormat:@"<FNVNxmLink %@ mod=%ld file=%ld web=%d>",
                     self.domain ?: @"?", (long)self.modId, (long)self.fileId, self.isWebURL ? 1 : 0];
}
@end

@implementation FNVNexusUser
- (NSString *)description {
    return [NSString stringWithFormat:@"<FNVNexusUser %@ premium=%d daily=%ld hourly=%ld>",
                     self.username ?: @"?", self.isPremium ? 1 : 0,
                     (long)self.dailyRemaining, (long)self.hourlyRemaining];
}
@end

@implementation FNVNexusModInfo
@end

@implementation FNVNexusDownloadLink
@end

#pragma mark - Download progress controller

@interface FNVNexusDownloadController : NSWindowController <NSURLSessionDownloadDelegate, NSWindowDelegate>
@property (nonatomic, strong) NSProgressIndicator *bar;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSURLSessionDownloadTask *task;
@property (nonatomic, copy) NSString *destinationDirectory;
@property (nonatomic, copy) NSString *filename;
@property (nonatomic, copy) NSString *displayTitle;
@property (nonatomic, strong) NSURL *sourceURL;
@property (nonatomic, copy) NSString *resultPath;
@property (nonatomic, strong) NSError *failure;
@property (atomic) BOOL cancelled;
@property (atomic) BOOL finished;
- (instancetype)initWithURL:(NSURL *)url
                destination:(NSString *)destination
                   filename:(NSString *)filename
                      title:(NSString *)title;
- (NSString *)runModal;
@end

@implementation FNVNexusDownloadController

- (instancetype)initWithURL:(NSURL *)url
                destination:(NSString *)destination
                   filename:(NSString *)filename
                      title:(NSString *)title {
    self = [super initWithWindow:nil];
    if (!self) return nil;
    _sourceURL = url;
    _destinationDirectory = [destination copy];
    _filename = [filename copy];
    _displayTitle = [title copy];
    [self buildWindow];
    return self;
}

- (void)buildWindow {
    NSRect frame = NSMakeRect(0, 0, 440, 130);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
                                                   styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    window.title = @"Downloading";
    window.releasedWhenClosed = NO;
    window.delegate = self;
    [window center];
    NSView *content = window.contentView;

    NSTextField *title = [NSTextField labelWithString:self.displayTitle.length ? self.displayTitle : @"Download"];
    title.frame = NSMakeRect(20, 98, 400, 18);
    title.font = [NSFont boldSystemFontOfSize:13];
    title.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [content addSubview:title];

    NSTextField *status = [NSTextField labelWithString:@"Contacting the Nexus…"];
    status.frame = NSMakeRect(20, 74, 400, 16);
    status.font = [NSFont systemFontOfSize:11];
    status.textColor = NSColor.secondaryLabelColor;
    status.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [content addSubview:status];
    self.statusLabel = status;

    NSProgressIndicator *bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20, 46, 400, 16)];
    bar.style = NSProgressIndicatorStyleBar;
    bar.indeterminate = NO;
    bar.minValue = 0;
    bar.maxValue = 100;
    bar.doubleValue = 0;
    [content addSubview:bar];
    self.bar = bar;

    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelClicked:)];
    cancel.frame = NSMakeRect(338, 8, 82, 28);
    cancel.keyEquivalent = @"\e";
    [content addSubview:cancel];

    self.window = window;
}

- (void)cancelClicked:(id)sender {
    (void)sender;
    self.cancelled = YES;
    [self.task cancel];
    self.statusLabel.stringValue = @"Cancelling…";
    [self finishWithError:FNVNexusError(FNVNexusErrorCancelled, @"Download cancelled.") path:nil];
}

- (void)finishWithError:(NSError *)error path:(NSString *)path {
    if (self.finished) return;
    self.finished = YES;
    self.failure = error;
    self.resultPath = path;
    [self.session invalidateAndCancel];
    [NSApp stopModal];
    [self.window orderOut:nil];
    // -[NSApp runModalForWindow:] only wakes up when the run loop sees another event. Posting a
    // dummy one makes the panel return immediately instead of waiting for a mouse move.
    NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                       location:NSZeroPoint
                                  modifierFlags:0
                                      timestamp:NSProcessInfo.processInfo.systemUptime
                                   windowNumber:self.window.windowNumber
                                        context:nil
                                        subtype:0
                                          data1:0
                                          data2:0];
    if (wake) [NSApp postEvent:wake atStart:YES];
}

- (NSString *)runModal {
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 60;
    config.timeoutIntervalForResource = 3600;
    config.HTTPAdditionalHeaders = @{
        @"Application-Name": kFNVNexusApplicationName,
        @"Application-Version": kFNVNexusApplicationVersion,
        @"User-Agent": [NSString stringWithFormat:@"%@/%@", kFNVNexusApplicationName,
                                                  kFNVNexusApplicationVersion],
    };
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config
                                                         delegate:self
                                                    delegateQueue:nil];
    self.session = session;
    self.task = [session downloadTaskWithURL:self.sourceURL];
    // Start the transfer from the run loop, never before the modal session exists: a very fast
    // failure (bad URL, 403) could otherwise call stopModal before runModalForWindow:.
    FNVNexusRunOnMainRunLoop(^{
        if (!self.finished) [self.task resume];
    });
    [NSApp runModalForWindow:self.window];
    [self.session invalidateAndCancel];
    return self.finished ? self.resultPath : nil;
}

- (void)updateStatusText:(NSString *)text {
    self.statusLabel.stringValue = text;
}

#pragma mark NSURLSessionDownloadDelegate

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    (void)session;
    (void)downloadTask;
    (void)bytesWritten;
    double writtenMB = (double)totalBytesWritten / (1024.0 * 1024.0);
    double progress = totalBytesExpectedToWrite > 0
        ? ((double)totalBytesWritten * 100.0) / (double)totalBytesExpectedToWrite
        : 0.0;
    NSString *text = totalBytesExpectedToWrite > 0
        ? [NSString stringWithFormat:@"%.1f of %.1f MB (%.0f%%)", writtenMB,
                                     (double)totalBytesExpectedToWrite / (1024.0 * 1024.0), progress]
        : [NSString stringWithFormat:@"%.1f MB", writtenMB];
    FNVNexusRunOnMainRunLoop(^{
        if (self.finished) return;
        self.bar.doubleValue = progress;
        [self updateStatusText:text];
    });
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    (void)session;
    NSHTTPURLResponse *http = (NSHTTPURLResponse *)downloadTask.response;
    NSInteger status = [http isKindOfClass:NSHTTPURLResponse.class] ? http.statusCode : 0;
    if (status != 200 && status != 206) {
        NSString *hint = status == 403
            ? @"Nexus refused the download (HTTP 403). Free accounts must use “Mod Manager Download”."
            : [NSString stringWithFormat:@"The Nexus returned HTTP %ld for this download.", (long)status];
        FNVNexusRunOnMainRunLoop(^{
            [self finishWithError:FNVNexusError(FNVNexusErrorHTTP, hint) path:nil];
        });
        return;
    }
    if (self.cancelled) return;

    // Prefer an explicit filename only when it is a real name; the CDN mirror may hand us a
    // percent-encoded path with a query string, so strip both before sanitizing.
    NSString *filename = self.filename.length > 0 ? self.filename : nil;
    if (filename.length == 0) filename = FNVNexusTrimmed(http.suggestedFilename);
    if (filename.length == 0) {
        filename = FNVNexusTrimmed(downloadTask.response.URL.lastPathComponent
                                       .stringByRemovingPercentEncoding);
    }
    if (filename.length == 0) {
        filename = FNVNexusTrimmed(downloadTask.originalRequest.URL.lastPathComponent
                                       .stringByRemovingPercentEncoding);
    }
    NSRange query = [filename rangeOfString:@"?"];
    if (query.location != NSNotFound) filename = [filename substringToIndex:query.location];
    NSRange fragment = [filename rangeOfString:@"#"];
    if (fragment.location != NSNotFound) filename = [filename substringToIndex:fragment.location];
    filename = FNVNexusSanitizedFilename(filename);
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:self.destinationDirectory
  withIntermediateDirectories:YES
                   attributes:nil
                        error:NULL];
    NSString *destination = FNVNexusUniquePath(self.destinationDirectory, filename);

    NSError *error = nil;
    BOOL moved = [fm moveItemAtURL:location toURL:[NSURL fileURLWithPath:destination] error:&error];
    if (!moved) {
        // Cross-volume temp directories cannot be renamed; fall back to a copy.
        moved = [fm copyItemAtURL:location toURL:[NSURL fileURLWithPath:destination] error:&error];
    }
    if (!moved) {
        NSError *failure = FNVNexusError(FNVNexusErrorFileSystem,
                                         [NSString stringWithFormat:@"Could not save the download: %@",
                                                                    error.localizedDescription ?: @"unknown error"]);
        FNVNexusRunOnMainRunLoop(^{
            [self finishWithError:failure path:nil];
        });
        return;
    }
    FNVNexusRunOnMainRunLoop(^{
        [self finishWithError:nil path:destination];
    });
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    (void)session;
    (void)task;
    if (!error) return;   // success is handled in didFinishDownloadingToURL:
    if (self.finished) return;
    NSError *failure = self.cancelled
        ? FNVNexusError(FNVNexusErrorCancelled, @"Download cancelled.")
        : FNVNexusError(FNVNexusErrorNetwork,
                        error.localizedDescription ?: @"The download failed.");
    FNVNexusRunOnMainRunLoop(^{
        [self finishWithError:failure path:nil];
    });
}

#pragma mark NSWindowDelegate

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    if (self.finished) return;
    self.cancelled = YES;
    [self.task cancel];
    [self finishWithError:FNVNexusError(FNVNexusErrorCancelled, @"Download cancelled.") path:nil];
}

@end

#pragma mark - Settings controller

// Shared, atomic 0600 writer for ~/Library/Application Support/MacBeth/nexus.json. It takes the
// whole dictionary so a preference update never drops the stored API key (and vice versa).
@interface FNVNexusClient (FNVNexusConfigPrivate)
+ (NSMutableDictionary<NSString *, id> *)configDictionary;
+ (BOOL)writeConfigDictionary:(NSDictionary<NSString *, id> *)json outError:(NSError **)outError;
+ (NSString *)applicationDisplayName:(NSURL *)appURL;
@end

// "<AppName> — <folder>" so ~/Applications and a build/ checkout are unambiguous.
static NSString *FNVNexusApplicationDisplayName(NSURL *appURL) {
    return [FNVNexusClient applicationDisplayName:appURL];
}

static NSString *FNVNexusHandlerMenuTitle(NSURL *appURL) {
    NSString *name = FNVNexusApplicationDisplayName(appURL);
    if (name.length == 0) return @"";
    NSString *folder = [appURL.standardizedURL.path stringByDeletingLastPathComponent];
    NSString *home = NSHomeDirectory().stringByStandardizingPath;
    if ([folder isEqualToString:home]) folder = @"~";
    else if ([folder hasPrefix:[home stringByAppendingString:@"/"]]) {
        folder = [@"~" stringByAppendingString:[folder substringFromIndex:home.length]];
    }
    if (folder.length == 0) return name;
    return [NSString stringWithFormat:@"%@ — %@", name, folder];
}

@interface FNVNexusSettingsController : NSWindowController <NSWindowDelegate>
@property (nonatomic, strong) NSSecureTextField *keyField;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSButton *nxmCheckbox;
@property (nonatomic, strong) NSTextField *nxmStatusLabel;
@property (nonatomic, strong) NSPopUpButton *handlerPopup;
@property (nonatomic, strong) NSButton *setDefaultButton;
@property (nonatomic, copy) NSString *savedKey;
@property (nonatomic, strong) FNVNexusUser *validatedUser;
@property (nonatomic) NSModalResponse resultCode;
- (instancetype)initWithParent:(NSWindow *)parent;
- (NSModalResponse)runModal;
@end

@implementation FNVNexusSettingsController

- (instancetype)initWithParent:(NSWindow *)parent {
    (void)parent;
    self = [super initWithWindow:nil];
    if (!self) return nil;
    _savedKey = [FNVNexusClient apiKey] ?: @"";
    [self buildWindow];
    return self;
}

- (void)buildWindow {
    NSRect frame = NSMakeRect(0, 0, 520, 390);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
                                                   styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    window.title = @"Nexus Mods";
    window.releasedWhenClosed = NO;
    window.delegate = self;
    [window center];
    self.window = window;
    NSView *content = window.contentView;

    // --- API key ------------------------------------------------------------
    NSTextField *title = [NSTextField labelWithString:@"Nexus Mods API Key"];
    title.frame = NSMakeRect(20, 352, 480, 20);
    title.font = [NSFont boldSystemFontOfSize:14];
    [content addSubview:title];

    NSTextField *hint = [NSTextField labelWithString:
        @"Click “Get API Key on Nexus…”, scroll to the bottom of the API Access page and copy "
        @"your Personal API Key (or an existing Mod Organizer 2 / third-party API key — any valid "
        @"key works). Saved in ~/Library/Application Support/MacBeth/nexus.json (0600)."];
    hint.frame = NSMakeRect(20, 302, 480, 44);
    hint.font = [NSFont systemFontOfSize:11];
    hint.textColor = NSColor.secondaryLabelColor;
    hint.lineBreakMode = NSLineBreakByWordWrapping;
    hint.maximumNumberOfLines = 3;
    [content addSubview:hint];

    NSSecureTextField *field = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(20, 266, 400, 24)];
    field.placeholderString = @"Paste your personal API key";
    field.stringValue = self.savedKey ?: @"";
    field.toolTip = @"Nexus Mods → My Account → API Access";
    [content addSubview:field];
    self.keyField = field;

    NSButton *validate = [NSButton buttonWithTitle:@"Validate" target:self action:@selector(validateClicked:)];
    validate.frame = NSMakeRect(428, 264, 72, 28);
    [content addSubview:validate];

    NSTextField *status = [NSTextField labelWithString:
        self.savedKey.length ? @"A saved API key is available." : @"No API key saved yet."];
    status.frame = NSMakeRect(20, 236, 480, 24);
    status.font = [NSFont systemFontOfSize:11];
    status.textColor = NSColor.secondaryLabelColor;
    status.lineBreakMode = NSLineBreakByWordWrapping;
    status.maximumNumberOfLines = 2;
    [content addSubview:status];
    self.statusLabel = status;

    // --- nxm:// handler -----------------------------------------------------
    NSBox *separator = [[NSBox alloc] initWithFrame:NSMakeRect(20, 218, 480, 5)];
    separator.boxType = NSBoxSeparator;
    [content addSubview:separator];

    NSTextField *nxmTitle = [NSTextField labelWithString:@"nxm:// Link Handler"];
    nxmTitle.frame = NSMakeRect(20, 190, 480, 20);
    nxmTitle.font = [NSFont boldSystemFontOfSize:13];
    [content addSubview:nxmTitle];

    NSButton *checkbox = [NSButton checkboxWithTitle:@"Handle incoming nxm:// links in MacBeth"
                                             target:self
                                             action:@selector(nxmToggleClicked:)];
    checkbox.frame = NSMakeRect(20, 164, 480, 20);
    checkbox.state = [FNVNexusClient isNxmHandlingEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    [content addSubview:checkbox];
    self.nxmCheckbox = checkbox;

    NSTextField *handlerLabel = [NSTextField labelWithString:@"System nxm:// handler:"];
    handlerLabel.frame = NSMakeRect(20, 132, 160, 20);
    handlerLabel.font = [NSFont systemFontOfSize:12];
    [content addSubview:handlerLabel];

    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(180, 128, 260, 26) pullsDown:NO];
    [content addSubview:popup];
    self.handlerPopup = popup;

    NSButton *setDefault = [NSButton buttonWithTitle:@"Set Default" target:self
                                              action:@selector(setDefaultClicked:)];
    setDefault.frame = NSMakeRect(448, 126, 64, 28);
    [content addSubview:setDefault];
    self.setDefaultButton = setDefault;

    NSTextField *nxmStatus = [NSTextField labelWithString:@""];
    nxmStatus.frame = NSMakeRect(20, 104, 480, 20);
    nxmStatus.font = [NSFont systemFontOfSize:11];
    nxmStatus.textColor = NSColor.secondaryLabelColor;
    nxmStatus.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [content addSubview:nxmStatus];
    self.nxmStatusLabel = nxmStatus;

    NSTextField *nxmHint = [NSTextField labelWithString:
        @"When multiple MacBeth games are installed, any one game set as the nxm:// handler "
        @"automatically forwards links (e.g. New Vegas, Oblivion, Skyrim) to the matching game app."];
    nxmHint.frame = NSMakeRect(20, 74, 480, 30);
    nxmHint.font = [NSFont systemFontOfSize:11];
    nxmHint.textColor = NSColor.secondaryLabelColor;
    nxmHint.lineBreakMode = NSLineBreakByWordWrapping;
    nxmHint.maximumNumberOfLines = 2;
    [content addSubview:nxmHint];

    NSButton *unregister = [NSButton buttonWithTitle:@"Unregister This App…" target:self
                                              action:@selector(unregisterClicked:)];
    unregister.frame = NSMakeRect(20, 40, 190, 28);
    unregister.toolTip = @"Removes this .app from the macOS nxm:// handler list (lsregister -u).";
    [content addSubview:unregister];

    // --- footer -------------------------------------------------------------
    NSButton *getKey = [NSButton buttonWithTitle:@"Get API Key on Nexus…" target:self
                                         action:@selector(getKeyClicked:)];
    getKey.frame = NSMakeRect(20, 8, 186, 30);
    [content addSubview:getKey];

    NSButton *clear = [NSButton buttonWithTitle:@"Clear" target:self action:@selector(clearClicked:)];
    clear.frame = NSMakeRect(214, 8, 60, 30);
    [content addSubview:clear];

    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelClicked:)];
    cancel.frame = NSMakeRect(366, 8, 66, 30);
    [content addSubview:cancel];

    NSButton *save = [NSButton buttonWithTitle:@"Save" target:self action:@selector(saveClicked:)];
    save.frame = NSMakeRect(438, 8, 62, 30);
    save.keyEquivalent = @"\r";
    [content addSubview:save];

    [self refreshHandlerPopup];
}

- (NSModalResponse)runModal {
    // Put the caret in the key field so a paste works without clicking first.
    [self.window makeFirstResponder:self.keyField];
    [NSApp runModalForWindow:self.window];
    [self.window orderOut:nil];
    return self.resultCode;
}

- (void)setStatusText:(NSString *)text color:(NSColor *)color {
    self.statusLabel.stringValue = text ?: @"";
    self.statusLabel.textColor = color ?: NSColor.secondaryLabelColor;
    [self.statusLabel displayIfNeeded];
    [self.window displayIfNeeded];
}

- (void)validateClicked:(id)sender {
    (void)sender;
    NSString *key = FNVNexusTrimmed(self.keyField.stringValue);
    if (key.length == 0) {
        [self setStatusText:@"Enter an API key before validating." color:NSColor.systemOrangeColor];
        return;
    }
    [self setStatusText:@"Validating with api.nexusmods.com…" color:NSColor.secondaryLabelColor];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        FNVNexusUser *user = nil;
        NSError *error = nil;
        BOOL ok = [FNVNexusClient validateApiKey:key outUser:&user outError:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (!ok) {
                strongSelf.validatedUser = nil;
                [strongSelf setStatusText:(error.localizedDescription ?: @"The API key could not be validated.")
                                    color:NSColor.systemRedColor];
                return;
            }
            strongSelf.validatedUser = user;
            [strongSelf setStatusText:
                [NSString stringWithFormat:@"%@ · %@ · %ld daily / %ld hourly requests left",
                    user.username.length ? user.username : @"Valid key",
                    user.isPremium ? @"Premium" : @"Free account",
                    (long)user.dailyRemaining, (long)user.hourlyRemaining]
                                color:NSColor.systemGreenColor];
        });
    });
}

- (void)getKeyClicked:(id)sender {
    (void)sender;
    NSURL *url = [NSURL URLWithString:@"https://www.nexusmods.com/users/myaccount?tab=api+access"];
    if (url) [NSWorkspace.sharedWorkspace openURL:url];
}

- (void)clearClicked:(id)sender {
    (void)sender;
    self.keyField.stringValue = @"";
    self.validatedUser = nil;
    [FNVNexusClient clearApiKey];
    self.savedKey = @"";
    [self setStatusText:@"Saved API key removed." color:NSColor.secondaryLabelColor];
}

- (void)cancelClicked:(id)sender {
    (void)sender;
    self.resultCode = NSModalResponseCancel;
    [NSApp stopModalWithCode:NSModalResponseCancel];
    [self.window orderOut:nil];
}

- (void)saveClicked:(id)sender {
    (void)sender;
    NSString *key = FNVNexusTrimmed(self.keyField.stringValue);
    NSError *error = nil;
    if (![FNVNexusClient saveApiKey:key outError:&error]) {
        [self setStatusText:(error.localizedDescription ?: @"Could not save the API key.")
                      color:NSColor.systemRedColor];
        return;
    }
    BOOL handlingEnabled = self.nxmCheckbox.state == NSControlStateValueOn;
    if (![FNVNexusClient setNxmHandlingEnabled:handlingEnabled outError:&error]) {
        [self setStatusText:(error.localizedDescription ?: @"Could not save the nxm:// setting.")
                      color:NSColor.systemRedColor];
        return;
    }
    self.savedKey = key;
    self.resultCode = NSModalResponseOK;
    [NSApp stopModalWithCode:NSModalResponseOK];
    [self.window orderOut:nil];
}

#pragma mark nxm:// handler UI

- (void)setNxmStatusText:(NSString *)text color:(NSColor *)color {
    self.nxmStatusLabel.stringValue = text ?: @"";
    self.nxmStatusLabel.textColor = color ?: NSColor.secondaryLabelColor;
    [self.nxmStatusLabel displayIfNeeded];
}

- (void)refreshHandlerPopup {
    NSArray<NSURL *> *handlers = [FNVNexusClient registeredNxmHandlerURLs];
    NSURL *current = [FNVNexusClient defaultNxmHandlerURL];

    [self.handlerPopup removeAllItems];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSString *currentTitle = nil;
    for (NSURL *appURL in handlers) {
        // Dedupe by path: two builds can share the same .app name, the folder disambiguates.
        NSString *key = appURL.standardizedURL.path;
        if (key.length == 0 || [seen containsObject:key]) continue;
        [seen addObject:key];
        NSString *title = FNVNexusHandlerMenuTitle(appURL);
        NSMenuItem *item = [self.handlerPopup.menu addItemWithTitle:title
                                                           action:NULL
                                                    keyEquivalent:@""];
        item.representedObject = appURL;
        if ([[current standardizedURL].path isEqualToString:key]) currentTitle = title;
    }
    // The current default may live outside the registered list (e.g. after a fresh install).
    if (!currentTitle && current) {
        currentTitle = FNVNexusHandlerMenuTitle(current);
        NSMenuItem *item = [self.handlerPopup.menu addItemWithTitle:currentTitle
                                                           action:NULL
                                                    keyEquivalent:@""];
        item.representedObject = current;
    }

    BOOL hasHandlers = self.handlerPopup.numberOfItems > 0;
    self.handlerPopup.enabled = hasHandlers;
    self.setDefaultButton.enabled = hasHandlers;
    if (currentTitle.length > 0) {
        NSInteger index = [self.handlerPopup indexOfItemWithTitle:currentTitle];
        if (index >= 0) [self.handlerPopup selectItemAtIndex:index];
        else [self.handlerPopup selectItemAtIndex:0];
        [self setNxmStatusText:[NSString stringWithFormat:@"macOS opens nxm:// links with %@.",
                                    currentTitle]
                         color:NSColor.secondaryLabelColor];
    } else {
        [self setNxmStatusText:@"No app is registered for nxm:// links on this Mac."
                         color:NSColor.systemOrangeColor];
    }
}

- (void)nxmToggleClicked:(id)sender {
    (void)sender;
    BOOL enabled = self.nxmCheckbox.state == NSControlStateValueOn;
    NSError *error = nil;
    if (![FNVNexusClient setNxmHandlingEnabled:enabled outError:&error]) {
        self.nxmCheckbox.state = enabled ? NSControlStateValueOff : NSControlStateValueOn;
        [self setNxmStatusText:(error.localizedDescription ?: @"Could not save the nxm:// setting.")
                         color:NSColor.systemRedColor];
        return;
    }
    [self setNxmStatusText:enabled ? @"Incoming nxm:// links are handled here."
                                  : @"Incoming nxm:// links are ignored by MacBeth."
                     color:NSColor.secondaryLabelColor];
}

- (void)setDefaultClicked:(id)sender {
    (void)sender;
    NSURL *appURL = self.handlerPopup.selectedItem.representedObject;
    if (!appURL) {
        [self setNxmStatusText:@"Pick an application first." color:NSColor.systemOrangeColor];
        return;
    }
    NSError *error = nil;
    if (![FNVNexusClient setDefaultNxmHandlerURL:appURL outError:&error]) {
        [self setNxmStatusText:(error.localizedDescription ?: @"Could not change the nxm:// handler.")
                         color:NSColor.systemRedColor];
        return;
    }
    [self refreshHandlerPopup];
    [self setNxmStatusText:[NSString stringWithFormat:@"nxm:// links now open with %@.",
                                FNVNexusHandlerMenuTitle(appURL)]
                     color:NSColor.systemGreenColor];
}

- (void)unregisterClicked:(id)sender {
    (void)sender;
    NSURL *appURL = NSBundle.mainBundle.bundleURL;
    NSString *name = FNVNexusApplicationDisplayName(appURL);
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = [NSString stringWithFormat:@"Unregister %@ from nxm:// handling?",
                             name.length > 0 ? name : @"this app"];
    alert.informativeText =
        @"macOS will stop offering this .app for nxm:// links until it is launched again or "
        @"re-registered (for example with lsregister -f). The game itself keeps working.";
    [alert addButtonWithTitle:@"Unregister"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;

    NSError *error = nil;
    if (![FNVNexusClient unregisterAppFromNxm:appURL outError:&error]) {
        [self setNxmStatusText:(error.localizedDescription ?: @"Could not unregister this app.")
                         color:NSColor.systemRedColor];
        return;
    }
    [self refreshHandlerPopup];
    [self setNxmStatusText:@"This app is no longer registered for nxm:// links."
                     color:NSColor.systemGreenColor];
}


- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    [NSApp stopModalWithCode:NSModalResponseCancel];
}

@end

#pragma mark - Client

@implementation FNVNexusClient

#pragma mark Domain & path helpers

+ (NSString *)nexusDomainForGameDir:(NSString *)gameDir {
    NSString *dir = FNVNexusTrimmed(gameDir).lowercaseString;
    if (dir.length == 0) return @"newvegas";
    if ([dir isEqualToString:@"falloutnv"] || [dir isEqualToString:@"newvegas"] ||
        [dir isEqualToString:@"falloutnewvegas"]) return @"newvegas";
    if ([dir isEqualToString:@"fallout3"]) return @"fallout3";
    if ([dir isEqualToString:@"oblivion"]) return @"oblivion";
    if ([dir isEqualToString:@"skyrim"]) return @"skyrim";
    return dir;
}

+ (NSString *)gameDirForNexusDomain:(NSString *)domain {
    NSString *value = FNVNexusTrimmed(domain).lowercaseString;
    if (value.length == 0) return nil;
    if ([value isEqualToString:@"newvegas"] || [value isEqualToString:@"falloutnv"]) return @"FalloutNV";
    if ([value isEqualToString:@"fallout3"]) return @"Fallout3";
    if ([value isEqualToString:@"oblivion"]) return @"Oblivion";
    if ([value isEqualToString:@"skyrim"]) return @"Skyrim";
    return nil;
}

+ (NSURL *)downloadsDirectoryForGameDir:(NSString *)gameDir {
    NSURL *appSupport = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                              inDomains:NSUserDomainMask].firstObject;
    NSString *base = appSupport.path ?: [@"~/Library/Application Support" stringByExpandingTildeInPath];
    NSString *dir = FNVNexusTrimmed(gameDir);
    if (dir.length == 0) dir = @"FalloutNV";
    NSString *path = [base stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"MacBeth/Downloads/%@", dir]];
    [NSFileManager.defaultManager createDirectoryAtPath:path
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

+ (NSURL *)nexusWebURLForGameDir:(NSString *)gameDir modId:(NSInteger)modId {
    if (modId <= 0) return nil;
    NSString *domain = [self nexusDomainForGameDir:gameDir];
    NSString *text = [NSString stringWithFormat:@"https://www.nexusmods.com/%@/mods/%ld",
                                                domain, (long)modId];
    return [NSURL URLWithString:text];
}

#pragma mark Link parsing

+ (FNVNxmLink *)parseNxmURLString:(NSString *)urlString {
    NSString *raw = FNVNexusTrimmed(urlString);
    if (raw.length == 0) return nil;
    NSURLComponents *components = [NSURLComponents componentsWithString:raw];
    if (!components) return nil;
    NSString *scheme = components.scheme.lowercaseString;
    BOOL isNxm = [scheme isEqualToString:@"nxm"];
    BOOL isWeb = [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"];
    if (!isNxm && !isWeb) return nil;

    NSString *host = components.host.lowercaseString;
    if (host.length == 0) return nil;
    if (isWeb && ![host isEqualToString:@"nexusmods.com"] &&
        ![host hasSuffix:@".nexusmods.com"]) {
        return nil;
    }

    NSMutableArray<NSString *> *path = [NSMutableArray array];
    for (NSString *component in [components.path componentsSeparatedByString:@"/"]) {
        if (component.length == 0 || [component isEqualToString:@"/"]) continue;
        [path addObject:component];
    }
    if (path.count == 0) return nil;

    NSMutableDictionary<NSString *, NSString *> *query = [NSMutableDictionary dictionary];
    for (NSURLQueryItem *item in components.queryItems) {
        if (item.name.length == 0) continue;
        query[item.name.lowercaseString] = item.value ?: @"";
    }

    NSString *domain = host;
    NSInteger modId = 0;
    NSInteger fileId = 0;

    if (isNxm) {
        // nxm://<domain>/mods/<modId>[/files/<fileId>]
        if (path.count < 2) return nil;
        if ([path[0] caseInsensitiveCompare:@"mods"] != NSOrderedSame) return nil;
        NSInteger parsedMod = path[1].integerValue;
        if (parsedMod <= 0) return nil;
        modId = parsedMod;
        if (path.count >= 4 && [path[2] caseInsensitiveCompare:@"files"] == NSOrderedSame) {
            fileId = path[3].integerValue;
        }
    } else {
        // https://www.nexusmods.com/<domain>/mods/<modId>[?file_id=...]
        if (path.count < 3) return nil;
        if ([path[1] caseInsensitiveCompare:@"mods"] != NSOrderedSame) return nil;
        domain = path[0].lowercaseString;
        NSInteger parsedMod = path[2].integerValue;
        if (parsedMod <= 0) return nil;
        modId = parsedMod;
        NSString *fileParam = query[@"file_id"] ?: query[@"fileid"];
        if (fileParam.length > 0) fileId = fileParam.integerValue;
    }

    FNVNxmLink *link = [[FNVNxmLink alloc] init];
    link.domain = domain;
    link.gameDir = [self gameDirForNexusDomain:domain];
    link.modId = modId;
    link.fileId = fileId;
    link.key = query[@"key"] ?: @"";
    link.expires = query[@"expires"] ?: @"";
    link.isWebURL = isWeb;
    return link;
}

#pragma mark Filename & version helpers

+ (NSInteger)guessModIdFromArchiveFilename:(NSString *)filename {
    NSString *leaf = FNVNexusTrimmed(filename).lastPathComponent;
    if (leaf.length == 0) return 0;
    NSString *base = leaf;
    NSString *ext = base.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"gz"] || [ext isEqualToString:@"xz"] || [ext isEqualToString:@"bz2"]) {
        base = base.stringByDeletingPathExtension;
        ext = base.pathExtension.lowercaseString;
    }
    (void)ext;
    base = base.stringByDeletingPathExtension;
    if (base.length == 0) return 0;

    NSArray<NSString *> *parts = [base componentsSeparatedByString:@"-"];
    if (parts.count < 2) return 0;

    NSCharacterSet *digits = NSCharacterSet.decimalDigitCharacterSet;
    NSUInteger trailing = 0;
    for (NSUInteger i = parts.count; i > 0; i--) {
        NSString *part = FNVNexusTrimmed(parts[i - 1]);
        if (part.length == 0) break;
        if ([part rangeOfCharacterFromSet:digits.invertedSet].location != NSNotFound) break;
        trailing++;
    }
    // The id must follow a real mod name ("./Mod-2672.zip", not "-2672.zip").
    if (trailing == 0 || trailing >= parts.count) return 0;
    NSUInteger index = parts.count - trailing;
    if (index >= parts.count) return 0;
    if (FNVNexusTrimmed(parts[index - 1]).length == 0) return 0;
    NSString *candidate = FNVNexusTrimmed(parts[index]);
    if (candidate.length == 0) return 0;
    long long value = candidate.longLongValue;
    if (value <= 0) return 0;
    return (NSInteger)value;
}

+ (BOOL)isRemoteVersion:(NSString *)remote newerThanLocal:(NSString *)local {
    NSArray<NSNumber *> *remoteParts = FNVNexusVersionComponents(remote);
    NSArray<NSNumber *> *localParts = FNVNexusVersionComponents(local);
    if (remoteParts.count == 0) return NO;
    if (localParts.count == 0) return YES;
    NSUInteger count = MAX(remoteParts.count, localParts.count);
    for (NSUInteger i = 0; i < count; i++) {
        long long remoteValue = i < remoteParts.count ? remoteParts[i].longLongValue : 0;
        long long localValue = i < localParts.count ? localParts[i].longLongValue : 0;
        if (remoteValue == localValue) continue;
        return remoteValue > localValue;
    }
    return NO;
}

#pragma mark API key storage

+ (NSString *)configFilePath {
    const char *override = getenv("MACBETH_NEXUS_CONFIG");
    if (override && override[0]) return @(override);
    NSURL *appSupport = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                              inDomains:NSUserDomainMask].firstObject;
    NSString *base = appSupport.path ?: [@"~/Library/Application Support" stringByExpandingTildeInPath];
    return [base stringByAppendingPathComponent:@"MacBeth/nexus.json"];
}

// The full nexus.json dictionary (empty when the file is missing/corrupt/plain text). Every writer
// starts from this so preferences and the API key never clobber each other.
+ (NSMutableDictionary<NSString *, id> *)configDictionary {
    NSData *data = [NSData dataWithContentsOfFile:[self configFilePath]];
    if (data.length == 0) return [NSMutableDictionary dictionary];
    id json = FNVNexusJSONObject(data);
    if (![json isKindOfClass:NSDictionary.class]) return [NSMutableDictionary dictionary];
    return [NSMutableDictionary dictionaryWithDictionary:(NSDictionary *)json];
}

+ (BOOL)writeConfigDictionary:(NSDictionary<NSString *, id> *)json outError:(NSError **)outError {
    NSString *path = [self configFilePath];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *parent = path.stringByDeletingLastPathComponent;
    NSError *error = nil;
    [fm createDirectoryAtPath:parent
  withIntermediateDirectories:YES
                   attributes:@{NSFilePosixPermissions: @(0700)}
                        error:&error];
    if (error && ![fm fileExistsAtPath:parent]) {
        if (outError) *outError = error;
        return NO;
    }
    NSMutableDictionary<NSString *, id> *payload = [NSMutableDictionary dictionaryWithDictionary:json];
    payload[@"application"] = kFNVNexusApplicationName;
    payload[@"savedAt"] = FNVNexusTimestamp();
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:&error];
    if (!data) {
        if (outError) {
            *outError = FNVNexusError(FNVNexusErrorParse,
                                      error.localizedDescription ?: @"Could not encode nexus.json.");
        }
        return NO;
    }
    if (![data writeToFile:path atomically:YES]) {
        if (outError) {
            *outError = FNVNexusError(FNVNexusErrorFileSystem,
                                      [NSString stringWithFormat:@"Could not write %@.", path]);
        }
        return NO;
    }
    if (chmod(path.fileSystemRepresentation, 0600) != 0) {
        if (outError) {
            *outError = FNVNexusError(FNVNexusErrorFileSystem,
                                      [NSString stringWithFormat:
                                          @"Could not restrict permissions on %@.", path]);
        }
        return NO;
    }
    return YES;
}

+ (NSString *)apiKey {
    NSString *path = [self configFilePath];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length == 0) return @"";
    id json = FNVNexusJSONObject(data);
    if (![json isKindOfClass:NSDictionary.class]) {
        // Tolerate a plain-text key file.
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        return FNVNexusTrimmed(text);
    }
    id value = ((NSDictionary *)json)[@"apiKey"];
    if (![value isKindOfClass:NSString.class]) value = ((NSDictionary *)json)[@"api_key"];
    return [value isKindOfClass:NSString.class] ? FNVNexusTrimmed(value) : @"";
}

+ (BOOL)saveApiKey:(NSString *)apiKey outError:(NSError **)outError {
    NSString *key = FNVNexusTrimmed(apiKey);
    if (key.length == 0) {
        [self clearApiKey];
        return YES;
    }
    NSMutableDictionary<NSString *, id> *json = [self configDictionary];
    json[@"apiKey"] = key;
    [json removeObjectForKey:@"api_key"];
    return [self writeConfigDictionary:json outError:outError];
}

+ (void)clearApiKey {
    NSString *path = [self configFilePath];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) return;
    NSMutableDictionary<NSString *, id> *json = [self configDictionary];
    [json removeObjectForKey:@"apiKey"];
    [json removeObjectForKey:@"api_key"];
    if (json[@"nxmEnabled"] != nil) {
        // Keep the stored nxm:// preference (a lone metadata file is deleted instead).
        [self writeConfigDictionary:json outError:NULL];
        return;
    }
    [NSFileManager.defaultManager removeItemAtPath:path error:NULL];
}

#pragma mark nxm:// handler preferences

+ (BOOL)isNxmHandlingEnabled {
    id value = [self configDictionary][@"nxmEnabled"];
    if ([value respondsToSelector:@selector(boolValue)]) return [value boolValue];
    return YES;  // Enabled by default: a single installed game just works after first launch.
}

+ (BOOL)setNxmHandlingEnabled:(BOOL)enabled outError:(NSError **)outError {
    NSMutableDictionary<NSString *, id> *json = [self configDictionary];
    json[@"nxmEnabled"] = @(enabled ? YES : NO);
    return [self writeConfigDictionary:json outError:outError];
}

#pragma mark Cross-app nxm:// handoff

// Bundle id prefix -> .app name on disk, for every MacBeth game.
static void FNVNexusHandoffNames(NSString *gameDir, NSString **outPrefix, NSString **outAppName) {
    NSString *dir = FNVNexusTrimmed(gameDir).lowercaseString;
    if ([dir isEqualToString:@"falloutnv"] || [dir isEqualToString:@"newvegas"] ||
        [dir isEqualToString:@"falloutnewvegas"] || [dir isEqualToString:@"fallout: new vegas"]) {
        *outPrefix = @"dev.fnvmac.";
        *outAppName = @"Fallout New Vegas.app";
        return;
    }
    if ([dir isEqualToString:@"fallout3"]) {
        *outPrefix = @"dev.fallout3mac.";
        *outAppName = @"Fallout 3.app";
        return;
    }
    if ([dir isEqualToString:@"oblivion"]) {
        *outPrefix = @"dev.oblivionmac.";
        *outAppName = @"Oblivion.app";
        return;
    }
    if ([dir isEqualToString:@"skyrim"]) {
        *outPrefix = @"dev.skyrimmac.";
        *outAppName = @"Skyrim.app";
        return;
    }
    *outPrefix = nil;
    *outAppName = nil;
}

// 0 for ~/Applications, 1 for /Applications, 2 for anything else (build/ checkouts, DMGs, …).
// Used so a real install always wins over a development build.
static NSInteger FNVNexusApplicationLocationRank(NSURL *appURL) {
    NSString *path = appURL.standardizedURL.path;
    if (path.length == 0) return 3;
    NSString *home = NSHomeDirectory().stringByStandardizingPath;
    NSString *userApps = [home stringByAppendingPathComponent:@"Applications"];
    NSString *parent = path.stringByDeletingLastPathComponent.stringByStandardizingPath;
    if ([parent isEqualToString:userApps]) return 0;
    if ([parent isEqualToString:@"/Applications"]) return 1;
    if ([path hasPrefix:@"/Volumes/"]) return 3;
    return 2;
}

+ (NSString *)applicationDisplayName:(NSURL *)appURL {
    if (!appURL) return @"";
    NSString *name = appURL.URLByDeletingPathExtension.lastPathComponent;
    if (name.length == 0) name = appURL.lastPathComponent;
    return name ?: @"";
}

+ (NSURL *)applicationURLForGameDir:(NSString *)gameDir {
    NSString *prefix = nil;
    NSString *appName = nil;
    FNVNexusHandoffNames(gameDir, &prefix, &appName);
    if (prefix.length == 0) return nil;

    NSMutableOrderedSet<NSURL *> *candidates = [NSMutableOrderedSet orderedSet];
    NSURL *probe = [NSURL URLWithString:@"nxm://probe"];
    if (@available(macOS 12.0, *)) {
        for (NSURL *appURL in [NSWorkspace.sharedWorkspace URLsForApplicationsToOpenURL:probe]) {
            NSString *bundleID = [NSBundle bundleWithURL:appURL].bundleIdentifier;
            if (bundleID.length > 0 && [bundleID hasPrefix:prefix]) [candidates addObject:appURL];
        }
    } else {
        NSURL *appURL = [NSWorkspace.sharedWorkspace URLForApplicationToOpenURL:probe];
        NSString *bundleID = [NSBundle bundleWithURL:appURL].bundleIdentifier;
        if (bundleID.length > 0 && [bundleID hasPrefix:prefix]) [candidates addObject:appURL];
    }

    // Fallback: the conventional install locations, even when Launch Services has not indexed
    // the app yet (a freshly copied .app is often not registered until it is launched once).
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *directories = [NSMutableArray array];
    [directories addObject:[NSHomeDirectory() stringByAppendingPathComponent:@"Applications"]];
    [directories addObject:@"/Applications"];
    for (NSString *directory in directories) {
        if (appName.length == 0) continue;
        NSString *path = [directory stringByAppendingPathComponent:appName];
        if (![fm fileExistsAtPath:path]) continue;
        NSURL *appURL = [NSURL fileURLWithPath:path isDirectory:YES];
        NSString *bundleID = [NSBundle bundleWithURL:appURL].bundleIdentifier;
        if (bundleID.length == 0 || [bundleID hasPrefix:prefix]) [candidates addObject:appURL];
    }

    NSURL *best = nil;
    NSInteger bestRank = NSIntegerMax;
    for (NSURL *appURL in candidates) {
        NSInteger rank = FNVNexusApplicationLocationRank(appURL);
        if (rank < bestRank) {
            best = appURL;
            bestRank = rank;
        }
    }
    return best;
}

+ (BOOL)forwardNxmURL:(NSURL *)url
            toGameDir:(NSString *)targetGameDir
           completion:(void (^)(BOOL forwarded))completion {
    if (![url isKindOfClass:NSURL.class]) return NO;
    NSURL *appURL = [self applicationURLForGameDir:targetGameDir];
    if (!appURL) {
        fprintf(stderr, "[nxm] no MacBeth app installed for %s\n",
                FNVNexusTrimmed(targetGameDir).UTF8String);
        return NO;
    }
    NSString *targetPath = appURL.standardizedURL.path;
    NSString *selfPath = NSBundle.mainBundle.bundleURL.standardizedURL.path;
    if (targetPath.length == 0 || [targetPath isEqualToString:selfPath]) return NO;

    fprintf(stderr, "[nxm] forwarding to %s\n", targetPath.UTF8String);
    NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
    [NSWorkspace.sharedWorkspace openURLs:@[url]
                      withApplicationAtURL:appURL
                             configuration:configuration
                         completionHandler:^(NSRunningApplication *app, NSError *error) {
        (void)app;
        BOOL forwarded = (error == nil);
        if (!forwarded) {
            fprintf(stderr, "[nxm] handoff to %s failed: %s\n",
                    targetPath.UTF8String,
                    (error.localizedDescription ?: @"unknown error").UTF8String);
        }
        if (completion) completion(forwarded);
    }];
    return YES;
}

#pragma mark System nxm:// handler

+ (NSURL *)defaultNxmHandlerURL {
    NSURL *probe = [NSURL URLWithString:@"nxm://probe"];
    if (!probe) return nil;
    return [NSWorkspace.sharedWorkspace URLForApplicationToOpenURL:probe];
}

+ (NSArray<NSURL *> *)registeredNxmHandlerURLs {
    NSURL *probe = [NSURL URLWithString:@"nxm://probe"];
    if (!probe) return @[];
    // Keyed by standardized path: two builds may share the same .app name.
    NSMutableDictionary<NSString *, NSURL *> *byPath = [NSMutableDictionary dictionary];
    if (@available(macOS 12.0, *)) {
        for (NSURL *appURL in [NSWorkspace.sharedWorkspace URLsForApplicationsToOpenURL:probe]) {
            if (![appURL isKindOfClass:NSURL.class]) continue;
            NSString *key = appURL.standardizedURL.path;
            if (key.length == 0 || byPath[key]) continue;
            byPath[key] = appURL;
        }
    } else {
        NSURL *appURL = [NSWorkspace.sharedWorkspace URLForApplicationToOpenURL:probe];
        NSString *key = [appURL isKindOfClass:NSURL.class] ? appURL.standardizedURL.path : nil;
        if (key.length > 0 && !byPath[key]) byPath[key] = appURL;
    }
    if (byPath.count == 0) return @[];
    return [byPath.allValues sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        NSComparisonResult byName = [FNVNexusApplicationDisplayName(a)
            localizedCaseInsensitiveCompare:FNVNexusApplicationDisplayName(b)];
        if (byName != NSOrderedSame) return byName;
        return [a.standardizedURL.path localizedCaseInsensitiveCompare:b.standardizedURL.path];
    }];
}

+ (BOOL)setDefaultNxmHandlerURL:(NSURL *)appURL outError:(NSError **)outError {
    if (appURL.path.length == 0) {
        if (outError) *outError = FNVNexusError(FNVNexusErrorFileSystem,
                                                @"No application was selected for nxm:// links.");
        return NO;
    }
    if (@available(macOS 12.0, *)) {
        dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
        __block NSError *failure = nil;
        [NSWorkspace.sharedWorkspace setDefaultApplicationAtURL:appURL
                                            toOpenURLsWithScheme:@"nxm"
                                             completionHandler:^(NSError *error) {
            failure = error;
            dispatch_semaphore_signal(semaphore);
        }];
        long waited = dispatch_semaphore_wait(semaphore,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)));
        if (waited != 0) {
            if (outError) *outError = FNVNexusError(FNVNexusErrorNetwork,
                @"macOS did not confirm the nxm:// handler change within 5 seconds.");
            return NO;
        }
        if (failure) {
            if (outError) *outError = FNVNexusError(FNVNexusErrorFileSystem,
                failure.localizedDescription ?: @"macOS refused the nxm:// handler change.");
            return NO;
        }
        return YES;
    }
    if (outError) *outError = FNVNexusError(FNVNexusErrorFileSystem,
        @"Changing the nxm:// handler needs macOS 12 or newer.");
    return NO;
}

+ (BOOL)unregisterAppFromNxm:(NSURL *)appURL outError:(NSError **)outError {
    NSString *path = appURL.standardizedURL.path;
    if (path.length == 0) {
        if (outError) *outError = FNVNexusError(FNVNexusErrorFileSystem,
                                                @"No application was selected to unregister.");
        return NO;
    }
    NSString *tool = @"/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister";
    if (![NSFileManager.defaultManager isExecutableFileAtPath:tool]) {
        if (outError) *outError = FNVNexusError(FNVNexusErrorFileSystem,
                                                @"The Launch Services tool lsregister was not found.");
        return NO;
    }
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:tool];
    task.arguments = @[@"-u", path];
    NSPipe *errorPipe = [NSPipe pipe];
    task.standardOutput = [NSPipe pipe];
    task.standardError = errorPipe;
    NSError *launchError = nil;
    if (![task launchAndReturnError:&launchError]) {
        if (outError) *outError = FNVNexusError(FNVNexusErrorFileSystem,
            launchError.localizedDescription ?: @"Could not run lsregister.");
        return NO;
    }
    [task waitUntilExit];
    if (task.terminationStatus != 0) {
        NSData *stderrData = [errorPipe.fileHandleForReading readDataToEndOfFile];
        NSString *text = [[NSString alloc] initWithData:stderrData encoding:NSUTF8StringEncoding];
        if (outError) *outError = FNVNexusError(FNVNexusErrorFileSystem,
            text.length > 0 ? FNVNexusTrimmed(text)
                            : [NSString stringWithFormat:@"lsregister exited with status %d.",
                                   task.terminationStatus]);
        return NO;
    }
    return YES;
}


#pragma mark JSON parsers

+ (FNVNexusUser *)parseUserJSON:(NSDictionary *)json headers:(NSDictionary *)headers {
    FNVNexusUser *user = [[FNVNexusUser alloc] init];
    NSDictionary *dict = [json isKindOfClass:NSDictionary.class] ? json : @{};
    id name = dict[@"name"];
    if (![name isKindOfClass:NSString.class]) name = dict[@"username"];
    user.username = [name isKindOfClass:NSString.class] ? name : @"";
    id premium = dict[@"is_premium"];
    user.isPremium = [premium respondsToSelector:@selector(boolValue)] ? [premium boolValue] : NO;
    NSString *daily = FNVNexusHeaderValue(headers, @"X-RL-Daily-Remaining");
    NSString *hourly = FNVNexusHeaderValue(headers, @"X-RL-Hourly-Remaining");
    if (daily.length == 0) daily = FNVNexusHeaderValue(headers, @"X-RL-Daily-Remaining-Limit");
    user.dailyRemaining = daily.length > 0 ? daily.integerValue : 0;
    user.hourlyRemaining = hourly.length > 0 ? hourly.integerValue : 0;
    return user;
}

+ (FNVNexusModInfo *)parseModInfoJSON:(NSDictionary *)json domain:(NSString *)domain {
    if (![json isKindOfClass:NSDictionary.class]) return nil;
    FNVNexusModInfo *info = [[FNVNexusModInfo alloc] init];
    id modId = json[@"mod_id"];
    info.modId = [modId respondsToSelector:@selector(integerValue)] ? [modId integerValue] : 0;
    info.domain = domain.length ? domain : ([json[@"domain_name"] isKindOfClass:NSString.class]
                                                ? json[@"domain_name"] : @"");
    id name = json[@"name"];
    info.name = [name isKindOfClass:NSString.class] ? name : @"";
    id version = json[@"version"];
    info.version = [version isKindOfClass:NSString.class] ? version : @"";
    id author = json[@"author"];
    info.author = [author isKindOfClass:NSString.class] ? author : @"";
    id summary = json[@"summary"];
    info.summary = [summary isKindOfClass:NSString.class] ? summary : @"";
    id status = json[@"status"];
    info.status = [status isKindOfClass:NSString.class] ? status : @"";
    return info;
}

+ (NSArray<FNVNexusDownloadLink *> *)parseDownloadLinksJSON:(id)json {
    NSMutableArray<FNVNexusDownloadLink *> *links = [NSMutableArray array];
    NSArray *array = nil;
    if ([json isKindOfClass:NSArray.class]) {
        array = json;
    } else if ([json isKindOfClass:NSDictionary.class]) {
        id nested = ((NSDictionary *)json)[@"download_links"];
        if ([nested isKindOfClass:NSArray.class]) array = nested;
    }
    for (id item in array) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *dict = item;
        id uri = dict[@"URI"];
        if (![uri isKindOfClass:NSString.class]) uri = dict[@"uri"];
        NSURL *url = [uri isKindOfClass:NSString.class] ? [NSURL URLWithString:uri] : nil;
        if (!url) continue;
        FNVNexusDownloadLink *link = [[FNVNexusDownloadLink alloc] init];
        id shortName = dict[@"short_name"];
        link.shortName = [shortName isKindOfClass:NSString.class] ? shortName : @"";
        id name = dict[@"name"];
        link.name = [name isKindOfClass:NSString.class] ? name : @"";
        link.uri = url;
        [links addObject:link];
    }
    return links;
}

#pragma mark Networking primitives

// Synchronous GET: the completion handler runs on the session's background delegate queue, so
// blocking the calling thread (often main) cannot deadlock.
+ (BOOL)performGET:(NSURL *)url
            apiKey:(NSString *)apiKey
           outData:(NSData **)outData
      outResponse:(NSHTTPURLResponse **)outResponse
          outError:(NSError **)outError {
    if (!url) {
        if (outError) *outError = FNVNexusError(FNVNexusErrorNetwork, @"Invalid Nexus API URL.");
        return NO;
    }
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 20;
    config.timeoutIntervalForResource = 60;
    NSMutableDictionary<NSString *, NSString *> *headers = [@{
        @"Application-Name": kFNVNexusApplicationName,
        @"Application-Version": kFNVNexusApplicationVersion,
        @"Accept": @"application/json",
        @"User-Agent": [NSString stringWithFormat:@"%@/%@", kFNVNexusApplicationName,
                                                  kFNVNexusApplicationVersion],
    } mutableCopy];
    NSString *key = FNVNexusTrimmed(apiKey);
    if (key.length > 0) headers[@"apikey"] = key;
    config.HTTPAdditionalHeaders = headers;

    NSURLSession *session = [NSURLSession sessionWithConfiguration:config
                                                         delegate:nil
                                                    delegateQueue:nil];
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block NSData *body = nil;
    __block NSHTTPURLResponse *http = nil;
    __block NSError *taskError = nil;
    NSURLSessionDataTask *task = [session dataTaskWithURL:url
                                        completionHandler:^(NSData *data, NSURLResponse *response,
                                                            NSError *error) {
        body = data;
        http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
        taskError = error;
        dispatch_semaphore_signal(semaphore);
    }];
    [task resume];
    long timedOut = dispatch_semaphore_wait(semaphore,
                                            dispatch_time(DISPATCH_TIME_NOW,
                                                          (int64_t)(25 * NSEC_PER_SEC)));
    [session finishTasksAndInvalidate];
    if (timedOut != 0) {
        if (outError) *outError = FNVNexusError(FNVNexusErrorNetwork,
                                                @"Timed out contacting api.nexusmods.com.");
        return NO;
    }
    if (taskError) {
        if (outError) {
            *outError = FNVNexusError(FNVNexusErrorNetwork,
                                      taskError.localizedDescription ?: @"The Nexus request failed.");
        }
        return NO;
    }
    if (outData) *outData = body;
    if (outResponse) *outResponse = http;
    NSInteger status = http ? http.statusCode : 0;
    if (status != 200) {
        if (outError) {
            NSString *message = nil;
            if (status == 401) {
                message = @"Nexus rejected the API key (HTTP 401). Check Nexus Settings.";
            } else if (status == 403) {
                message = key.length == 0
                    ? @"Nexus requires authentication (HTTP 403). Free accounts must use the "
                      @"“Mod Manager Download” button (nxm:// link with key) or a Nexus Premium account."
                    : @"Nexus refused the request (HTTP 403). The API key may lack access to this file.";
            } else if (status == 404) {
                message = @"The Nexus API returned HTTP 404 for this request.";
            } else if (status == 429) {
                message = @"Nexus rate limit hit (HTTP 429). Try again later.";
            } else if (status == 0) {
                message = @"The Nexus API returned no HTTP response.";
            } else {
                message = [NSString stringWithFormat:@"The Nexus API returned HTTP %ld.",
                                                     (long)status];
            }
            *outError = FNVNexusError(FNVNexusErrorHTTP, message);
        }
        return NO;
    }
    return YES;
}

#pragma mark API v1

+ (BOOL)validateApiKey:(NSString *)apiKey
               outUser:(FNVNexusUser **)outUser
              outError:(NSError **)outError {
    if (FNVNexusTrimmed(apiKey).length == 0) {
        if (outError) *outError = FNVNexusError(FNVNexusErrorMissingKey, @"No Nexus API key is saved.");
        return NO;
    }
    NSURL *url = [NSURL URLWithString:[kFNVNexusAPIBase stringByAppendingString:@"/users/validate"]];
    NSData *data = nil;
    NSHTTPURLResponse *response = nil;
    if (![self performGET:url apiKey:apiKey outData:&data outResponse:&response outError:outError]) {
        return NO;
    }
    id json = FNVNexusJSONObject(data);
    if (![json isKindOfClass:NSDictionary.class]) {
        if (outError) *outError = FNVNexusError(FNVNexusErrorParse,
                                                @"The Nexus validate response was not JSON.");
        return NO;
    }
    if (outUser) *outUser = [self parseUserJSON:json headers:response.allHeaderFields];
    return YES;
}

+ (BOOL)fetchModInfoForDomain:(NSString *)domain
                        modId:(NSInteger)modId
                      outInfo:(FNVNexusModInfo **)outInfo
                     outError:(NSError **)outError {
    NSString *slug = FNVNexusTrimmed(domain).lowercaseString;
    if (slug.length == 0 || modId <= 0) {
        if (outError) *outError = FNVNexusError(FNVNexusErrorParse,
                                                @"A Nexus domain and mod id are required.");
        return NO;
    }
    NSString *path = [NSString stringWithFormat:@"/games/%@/mods/%ld", slug, (long)modId];
    NSURL *url = [NSURL URLWithString:[kFNVNexusAPIBase stringByAppendingString:path]];
    NSData *data = nil;
    NSHTTPURLResponse *response = nil;
    (void)response;
    if (![self performGET:url apiKey:[self apiKey] outData:&data outResponse:&response outError:outError]) {
        return NO;
    }
    id json = FNVNexusJSONObject(data);
    FNVNexusModInfo *info = [self parseModInfoJSON:[json isKindOfClass:NSDictionary.class] ? json : nil
                                            domain:slug];
    if (!info) {
        if (outError) *outError = FNVNexusError(FNVNexusErrorParse,
                                                @"The Nexus mod info response could not be parsed.");
        return NO;
    }
    if (info.modId == 0) info.modId = modId;
    if (outInfo) *outInfo = info;
    return YES;
}

+ (BOOL)fetchDownloadLinksForLink:(FNVNxmLink *)link
                         outLinks:(NSArray<FNVNexusDownloadLink *> **)outLinks
                         outError:(NSError **)outError {
    if (!link) {
        if (outError) *outError = FNVNexusError(FNVNexusErrorParse, @"No nxm:// link was supplied.");
        return NO;
    }
    if (link.fileId <= 0) {
        if (outError) {
            *outError = FNVNexusError(FNVNexusErrorParse,
                                      @"This link does not name a file id. Open the mod page on "
                                      @"Nexus and use “Mod Manager Download” on a specific file.");
        }
        return NO;
    }
    NSString *slug = link.domain.length ? link.domain.lowercaseString
                                        : [self nexusDomainForGameDir:link.gameDir];
    NSString *path = [NSString stringWithFormat:@"/games/%@/mods/%ld/files/%ld/download_link.json",
                                                slug, (long)link.modId, (long)link.fileId];
    if (link.key.length > 0 && link.expires.length > 0) {
        path = [path stringByAppendingFormat:@"?key=%@&expires=%@",
                    [link.key stringByAddingPercentEncodingWithAllowedCharacters:
                        NSCharacterSet.URLQueryAllowedCharacterSet] ?: link.key,
                    [link.expires stringByAddingPercentEncodingWithAllowedCharacters:
                        NSCharacterSet.URLQueryAllowedCharacterSet] ?: link.expires];
    }
    NSURL *url = [NSURL URLWithString:[kFNVNexusAPIBase stringByAppendingString:path]];
    NSData *data = nil;
    NSHTTPURLResponse *response = nil;
    NSError *requestError = nil;
    if (![self performGET:url apiKey:[self apiKey] outData:&data outResponse:&response
                 outError:&requestError]) {
        NSInteger status = response ? response.statusCode : 0;
        if (status == 403 && link.key.length == 0 && outError) {
            *outError = FNVNexusError(FNVNexusErrorHTTP,
                @"Nexus refused the download link (HTTP 403). Free Nexus accounts must use the "
                @"“Mod Manager Download” button (nxm:// link with key) or a Nexus Premium account.");
        } else if (outError) {
            *outError = requestError;
        }
        return NO;
    }
    id json = FNVNexusJSONObject(data);
    NSArray<FNVNexusDownloadLink *> *links = [self parseDownloadLinksJSON:json];
    if (links.count == 0) {
        if (outError) {
            *outError = FNVNexusError(FNVNexusErrorParse,
                                      @"The Nexus API returned no download links for this file.");
        }
        return NO;
    }
    if (outLinks) *outLinks = links;
    return YES;
}

#pragma mark Downloads

+ (NSString *)downloadArchiveFromURL:(NSURL *)url
                         toDirectory:(NSURL *)destDir
                   suggestedFilename:(NSString *)suggestedFilename
                        displayTitle:(NSString *)title
                            outError:(NSError **)outError {
    if (!url || !destDir.path.length) {
        if (outError) *outError = FNVNexusError(FNVNexusErrorNetwork,
                                                @"No download URL or destination directory.");
        return nil;
    }
    [NSFileManager.defaultManager createDirectoryAtPath:destDir.path
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    // The panel must be able to become key even when the app was launched as an accessory.
    [NSApp activateIgnoringOtherApps:YES];

    FNVNexusDownloadController *controller =
        [[FNVNexusDownloadController alloc] initWithURL:url
                                            destination:destDir.path
                                               filename:suggestedFilename
                                                  title:title];
    NSString *path = [controller runModal];
    if (!path && outError) {
        *outError = controller.failure ?: FNVNexusError(FNVNexusErrorCancelled,
                                                        @"The download did not complete.");
    }
    return path;
}

#pragma mark Settings UI

+ (void)presentSettingsFromWindow:(NSWindow *)parentWindow {
    if (!NSApp) return;
    FNVNexusSettingsController *controller = [[FNVNexusSettingsController alloc] initWithParent:parentWindow];
    [controller runModal];
}

@end
