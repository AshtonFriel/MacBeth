#pragma once

#import <AppKit/AppKit.h>

// Phase 3A: Nexus Mods API v1 client, nxm:// link handling and the download manager.
//
// Self-contained: Foundation + AppKit only, no third-party dependencies. Every network entry
// point is synchronous (NSURLSession on a background delegate queue + semaphore) so it can be
// driven from the modal mod-manager UI. All parsing / mapping helpers are pure and are exercised
// offline by tests/nexus_client_test.py.

@class FNVNexusUser;
@class FNVNexusModInfo;

#pragma mark - Models

// One parsed nxm:// link or Nexus mod web URL.
@interface FNVNxmLink : NSObject
@property (nonatomic, copy) NSString *domain;    // newvegas, fallout3, oblivion, skyrim
@property (nonatomic, copy) NSString *gameDir;   // FalloutNV, Fallout3, Oblivion, Skyrim
@property (nonatomic) NSInteger modId;
@property (nonatomic) NSInteger fileId;          // 0 when the link has no file component
@property (nonatomic, copy) NSString *key;       // nxm download key (Premium API auth)
@property (nonatomic, copy) NSString *expires;   // nxm key expiry (seconds since epoch, as text)
@property (nonatomic) BOOL isWebURL;             // YES for https://www.nexusmods.com/... links
@end

// The authenticated user, as returned by /v1/users/validate plus the rate-limit headers.
@interface FNVNexusUser : NSObject
@property (nonatomic, copy) NSString *username;
@property (nonatomic) BOOL isPremium;
@property (nonatomic) NSInteger dailyRemaining;
@property (nonatomic) NSInteger hourlyRemaining;
@end

// A mod's metadata from /v1/games/<domain>/mods/<id>.
@interface FNVNexusModInfo : NSObject
@property (nonatomic) NSInteger modId;
@property (nonatomic, copy) NSString *domain;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *author;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic, copy) NSString *status;
@end

// One entry of /v1/games/<domain>/mods/<id>/files/<fileid>/download_link.json.
@interface FNVNexusDownloadLink : NSObject
@property (nonatomic, copy) NSString *shortName;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong) NSURL *uri;
@end

#pragma mark - Client

@interface FNVNexusClient : NSObject

#pragma mark Domain & path helpers

// Fallout3 -> fallout3, FalloutNV -> newvegas, Oblivion -> oblivion, Skyrim -> skyrim.
+ (NSString *)nexusDomainForGameDir:(NSString *)gameDir;
// Reverse map; also accepts "falloutnv" as an alias for newvegas.
+ (NSString *)gameDirForNexusDomain:(NSString *)domain;
// ~/Library/Application Support/MacBeth/Downloads/<gameDir>/
+ (NSURL *)downloadsDirectoryForGameDir:(NSString *)gameDir;
// https://www.nexusmods.com/<domain>/mods/<modId>
+ (NSURL *)nexusWebURLForGameDir:(NSString *)gameDir modId:(NSInteger)modId;

#pragma mark Link, filename & version helpers

// Parses nxm://<domain>/mods/<modId>/files/<fileId>?key=...&expires=... and
// https://www.nexusmods.com/<domain>/mods/<modId>[?file_id=...]. Returns nil for anything else.
+ (FNVNxmLink *)parseNxmURLString:(NSString *)urlString;

// Extracts the Nexus mod id from a standard archive name ("Fellout_1_21R2-2672.7z" -> 2672).
// Returns 0 when the name does not follow the <name>-<modId>-<fileId>(-<version>) pattern.
+ (NSInteger)guessModIdFromArchiveFilename:(NSString *)filename;

// Natural numeric comparison (1.10 > 1.2, 1.2.1 > 1.2, 1.0 == 1.0.0).
+ (BOOL)isRemoteVersion:(NSString *)remote newerThanLocal:(NSString *)local;

#pragma mark API key storage

// ~/Library/Application Support/MacBeth/nexus.json, overridable with MACBETH_NEXUS_CONFIG.
+ (NSString *)configFilePath;
+ (NSString *)apiKey;
// Writes the JSON atomically and restricts permissions to 0600. Preserves other keys
// already stored in nexus.json (nxmEnabled in particular).
+ (BOOL)saveApiKey:(NSString *)apiKey outError:(NSError **)outError;
+ (void)clearApiKey;

#pragma mark nxm:// handler preferences

// "nxmEnabled" in nexus.json: defaults to YES when no preference was stored yet.
+ (BOOL)isNxmHandlingEnabled;
// Persists "nxmEnabled" atomically (0600) without touching the saved apiKey.
+ (BOOL)setNxmHandlingEnabled:(BOOL)enabled outError:(NSError **)outError;

#pragma mark Cross-app nxm:// handoff

// The installed MacBeth .app that owns gameDir (FalloutNV / Fallout3 / Oblivion / Skyrim),
// or nil when that game is not installed. May return this very app: compare
// NSBundle.mainBundle.bundleURL.standardizedURL.path before treating it as a handoff target.
+ (NSURL *)applicationURLForGameDir:(NSString *)gameDir;
// Hands url to the MacBeth .app that owns targetGameDir. Returns YES when a handoff towards a
// *different* app was initiated (completion then reports whether macOS opened it); NO when the
// target app is missing or is this app, so the caller keeps handling the link locally.
+ (BOOL)forwardNxmURL:(NSURL *)url
            toGameDir:(NSString *)targetGameDir
           completion:(void (^)(BOOL forwarded))completion;

#pragma mark System nxm:// handler

// The .app macOS currently opens for nxm:// URLs (nil when nothing is registered).
+ (NSURL *)defaultNxmHandlerURL;
// Every .app registered for nxm://, deduplicated and sorted by display name.
+ (NSArray<NSURL *> *)registeredNxmHandlerURLs;
// Requires macOS 12+: changes the system-wide nxm:// handler.
+ (BOOL)setDefaultNxmHandlerURL:(NSURL *)appURL outError:(NSError **)outError;
// Removes appURL from Launch Services' nxm:// registrations (lsregister -u).
+ (BOOL)unregisterAppFromNxm:(NSURL *)appURL outError:(NSError **)outError;

#pragma mark JSON parsers (pure, offline-testable)

+ (FNVNexusUser *)parseUserJSON:(NSDictionary *)json headers:(NSDictionary *)headers;
+ (FNVNexusModInfo *)parseModInfoJSON:(NSDictionary *)json domain:(NSString *)domain;
+ (NSArray<FNVNexusDownloadLink *> *)parseDownloadLinksJSON:(id)json;

#pragma mark Nexus API v1

+ (BOOL)validateApiKey:(NSString *)apiKey
               outUser:(FNVNexusUser **)outUser
              outError:(NSError **)outError;
+ (BOOL)fetchModInfoForDomain:(NSString *)domain
                        modId:(NSInteger)modId
                      outInfo:(FNVNexusModInfo **)outInfo
                     outError:(NSError **)outError;
+ (BOOL)fetchDownloadLinksForLink:(FNVNxmLink *)link
                         outLinks:(NSArray<FNVNexusDownloadLink *> **)outLinks
                         outError:(NSError **)outError;

#pragma mark Downloads

// Modal progress window + NSURLSessionDownloadTask. Returns the installed archive path, or nil on
// failure/cancel (outError receives NSError with a "cancelled" code for user cancels).
+ (NSString *)downloadArchiveFromURL:(NSURL *)url
                         toDirectory:(NSURL *)destDir
                   suggestedFilename:(NSString *)suggestedFilename
                        displayTitle:(NSString *)title
                            outError:(NSError **)outError;

#pragma mark Settings UI

+ (void)presentSettingsFromWindow:(NSWindow *)parentWindow;

@end
