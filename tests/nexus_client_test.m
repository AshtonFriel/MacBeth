// Automated checks for Phase 3A: the Nexus Mods API v1 client (macos/FNVNexusClient.m).
//
// Covers the offline surface only: gameDir <-> Nexus domain mapping, download folder and mod web
// URL shapes, nxm:// and www.nexusmods.com link parsing, Nexus archive-name mod id guessing,
// natural version comparison, the 0600 API-key store (redirected with MACBETH_NEXUS_CONFIG), the
// persisted nxmEnabled nxm:// handler preference and the /users/validate, /mods/<id> and
// /download_link.json JSON parsers.
//
// 100% offline: nothing here performs an HTTP request; the live API entry points are only
// checked for their offline guard rails (missing key / missing file id).

#import <Foundation/Foundation.h>
#import <sys/stat.h>

#import "FNVNexusClient.h"

static NSUInteger gChecks = 0;
static NSUInteger gFailures = 0;

static void FNVCheck(BOOL condition, NSString *label) {
    gChecks++;
    if (condition) {
        printf("ok %lu - %s\n", (unsigned long)gChecks, label.UTF8String);
    } else {
        gFailures++;
        printf("not ok %lu - %s\n", (unsigned long)gChecks, label.UTF8String);
    }
}

static void FNVCheckEqual(id actual, id expected, NSString *label) {
    BOOL ok = (actual == expected) || [actual isEqual:expected];
    if (!ok) {
        printf("# expected %s, got %s\n",
               [[expected description] ?: @"(nil)" UTF8String],
               [[actual description] ?: @"(nil)" UTF8String]);
    }
    FNVCheck(ok, label);
}

static void FNVCheckEqualInteger(NSInteger actual, NSInteger expected, NSString *label) {
    if (actual != expected) {
        printf("# expected %ld, got %ld\n", (long)expected, (long)actual);
    }
    FNVCheck(actual == expected, label);
}

#pragma mark - Domain mapping

static void FNVTestDomainMapping(void) {
    FNVCheckEqual([FNVNexusClient nexusDomainForGameDir:@"FalloutNV"], @"newvegas", @"FalloutNV -> newvegas");
    FNVCheckEqual([FNVNexusClient nexusDomainForGameDir:@"Fallout3"], @"fallout3", @"Fallout3 -> fallout3");
    FNVCheckEqual([FNVNexusClient nexusDomainForGameDir:@"Oblivion"], @"oblivion", @"Oblivion -> oblivion");
    FNVCheckEqual([FNVNexusClient nexusDomainForGameDir:@"Skyrim"], @"skyrim", @"Skyrim -> skyrim");
    FNVCheckEqual([FNVNexusClient nexusDomainForGameDir:@"falloutnv"], @"newvegas",
                  @"lowercase falloutnv -> newvegas");
    FNVCheckEqual([FNVNexusClient nexusDomainForGameDir:@" skyrim "], @"skyrim",
                  @"padded, lowercase skyrim -> skyrim");
    FNVCheckEqual([FNVNexusClient nexusDomainForGameDir:@""], @"newvegas",
                  @"empty gameDir falls back to newvegas");

    FNVCheckEqual([FNVNexusClient gameDirForNexusDomain:@"newvegas"], @"FalloutNV",
                  @"newvegas -> FalloutNV");
    FNVCheckEqual([FNVNexusClient gameDirForNexusDomain:@"falloutnv"], @"FalloutNV",
                  @"falloutnv alias -> FalloutNV");
    FNVCheckEqual([FNVNexusClient gameDirForNexusDomain:@"fallout3"], @"Fallout3",
                  @"fallout3 -> Fallout3");
    FNVCheckEqual([FNVNexusClient gameDirForNexusDomain:@"Oblivion"], @"Oblivion",
                  @"Oblivion (capitalized input) -> Oblivion");
    FNVCheckEqual([FNVNexusClient gameDirForNexusDomain:@"skyrim"], @"Skyrim",
                  @"skyrim -> Skyrim");
    FNVCheck([FNVNexusClient gameDirForNexusDomain:@"stardewvalley"] == nil,
             @"unknown domain maps to nil");
    FNVCheck([FNVNexusClient gameDirForNexusDomain:@""] == nil,
             @"empty domain maps to nil");

    // Round trip for every supported game.
    for (NSString *gameDir in @[@"FalloutNV", @"Fallout3", @"Oblivion", @"Skyrim"]) {
        NSString *domain = [FNVNexusClient nexusDomainForGameDir:gameDir];
        FNVCheckEqual([FNVNexusClient gameDirForNexusDomain:domain], gameDir,
                      [NSString stringWithFormat:@"round trip %@", gameDir]);
    }
}

static void FNVTestPathsAndWebURL(void) {
    NSURL *downloads = [FNVNexusClient downloadsDirectoryForGameDir:@"FalloutNV"];
    FNVCheck([downloads.path hasSuffix:@"MacBeth/Downloads/FalloutNV"],
             @"downloads directory ends in MacBeth/Downloads/FalloutNV");
    FNVCheck(downloads.isFileURL, @"downloads directory is a file URL");

    NSURL *skyrimDownloads = [FNVNexusClient downloadsDirectoryForGameDir:@"Skyrim"];
    FNVCheck([skyrimDownloads.path hasSuffix:@"MacBeth/Downloads/Skyrim"],
             @"downloads directory is per game");

    NSURL *web = [FNVNexusClient nexusWebURLForGameDir:@"FalloutNV" modId:2672];
    FNVCheckEqual(web.absoluteString, @"https://www.nexusmods.com/newvegas/mods/2672",
                  @"Nexus web URL for FalloutNV mod 2672");
    FNVCheckEqual([FNVNexusClient nexusWebURLForGameDir:@"Oblivion" modId:43].absoluteString,
                  @"https://www.nexusmods.com/oblivion/mods/43",
                  @"Nexus web URL for Oblivion mod 43");
    FNVCheck([FNVNexusClient nexusWebURLForGameDir:@"FalloutNV" modId:0] == nil,
             @"mod id 0 produces no web URL");
}

#pragma mark - nxm:// parsing

static void FNVTestNxmParsing(void) {
    FNVNxmLink *full = [FNVNexusClient parseNxmURLString:
        @"nxm://newvegas/mods/2672/files/91234?key=abcDEF123&expires=1700000000&user_id=42"];
    FNVCheck(full != nil, @"parses a full nxm:// link");
    FNVCheckEqual(full.domain, @"newvegas", @"nxm domain");
    FNVCheckEqual(full.gameDir, @"FalloutNV", @"nxm gameDir");
    FNVCheckEqualInteger(full.modId, 2672, @"nxm mod id");
    FNVCheckEqualInteger(full.fileId, 91234, @"nxm file id");
    FNVCheckEqual(full.key, @"abcDEF123", @"nxm key");
    FNVCheckEqual(full.expires, @"1700000000", @"nxm expires");
    FNVCheck(!full.isWebURL, @"nxm link is not a web URL");

    FNVNxmLink *minimal = [FNVNexusClient parseNxmURLString:@"nxm://fallout3/mods/21501/files/77"];
    FNVCheck(minimal != nil, @"parses a minimal nxm:// link");
    FNVCheckEqualInteger(minimal.modId, 21501, @"minimal nxm mod id");
    FNVCheckEqualInteger(minimal.fileId, 77, @"minimal nxm file id");
    FNVCheckEqual(minimal.key, @"", @"minimal nxm has empty key");
    FNVCheckEqual(minimal.expires, @"", @"minimal nxm has empty expires");

    FNVNxmLink *noFile = [FNVNexusClient parseNxmURLString:@"nxm://skyrim/mods/3863"];
    FNVCheck(noFile != nil, @"parses an nxm:// link without a file component");
    FNVCheckEqualInteger(noFile.modId, 3863, @"nxm mod id without file");
    FNVCheckEqualInteger(noFile.fileId, 0, @"nxm fileId defaults to 0");
    FNVCheckEqual(noFile.gameDir, @"Skyrim", @"nxm skyrim gameDir");

    FNVNxmLink *web = [FNVNexusClient parseNxmURLString:
        @"https://www.nexusmods.com/newvegas/mods/2672"];
    FNVCheck(web != nil, @"parses a Nexus mod web URL");
    FNVCheck(web.isWebURL, @"web URL is flagged isWebURL");
    FNVCheckEqualInteger(web.modId, 2672, @"web URL mod id");
    FNVCheckEqualInteger(web.fileId, 0, @"web URL without file_id has fileId 0");
    FNVCheckEqual(web.gameDir, @"FalloutNV", @"web URL gameDir");

    FNVNxmLink *webFile = [FNVNexusClient parseNxmURLString:
        @"https://www.nexusmods.com/oblivion/mods/43?file_id=9876"];
    FNVCheck(webFile != nil, @"parses a Nexus web URL with file_id");
    FNVCheck(webFile.isWebURL, @"web URL with file_id is flagged isWebURL");
    FNVCheckEqualInteger(webFile.modId, 43, @"web URL file_id mod id");
    FNVCheckEqualInteger(webFile.fileId, 9876, @"web URL file_id query parsed");
    FNVCheckEqual(webFile.gameDir, @"Oblivion", @"web URL with file_id gameDir");

    FNVNxmLink *httpWeb = [FNVNexusClient parseNxmURLString:
        @"http://nexusmods.com/skyrim/mods/3863/?file_id=1"];
    FNVCheck(httpWeb != nil, @"parses an http:// nexusmods.com URL");
    FNVCheckEqualInteger(httpWeb.fileId, 1, @"http web URL file_id parsed");

    FNVCheck([FNVNexusClient parseNxmURLString:nil] == nil, @"nil URL string is rejected");
    FNVCheck([FNVNexusClient parseNxmURLString:@""] == nil, @"empty URL string is rejected");
    FNVCheck([FNVNexusClient parseNxmURLString:@"not a url"] == nil, @"garbage string is rejected");
    FNVCheck([FNVNexusClient parseNxmURLString:@"https://example.com/newvegas/mods/2672"] == nil,
             @"non-Nexus https host is rejected");
    FNVCheck([FNVNexusClient parseNxmURLString:@"nxm://newvegas/mods/notanumber"] == nil,
             @"non-numeric nxm mod id is rejected");
    FNVCheck([FNVNexusClient parseNxmURLString:@"nxm://newvegas/"] == nil,
             @"nxm URL without a mod path is rejected");
    FNVCheck([FNVNexusClient parseNxmURLString:@"file:///tmp/mod.7z"] == nil,
             @"file:// URLs are rejected");
    FNVCheck([FNVNexusClient parseNxmURLString:@"https://www.nexusmods.com/newvegas/mods"] == nil,
             @"web URL without a mod id is rejected");
}

#pragma mark - Archive filename -> mod id

static void FNVTestGuessModId(void) {
    FNVCheckEqualInteger([FNVNexusClient guessModIdFromArchiveFilename:@"Fellout_1_21R2-2672.7z"],
                         2672, @"Fellout_1_21R2-2672.7z -> 2672");
    FNVCheckEqualInteger([FNVNexusClient guessModIdFromArchiveFilename:
                             @"Colorful_Pipboy_Map_Icons-21501-1-0.zip"],
                         21501, @"Colorful_Pipboy_Map_Icons-21501-1-0.zip -> 21501");
    FNVCheckEqualInteger([FNVNexusClient guessModIdFromArchiveFilename:@"MTUI-43.zip"],
                         43, @"MTUI-43.zip -> 43");
    FNVCheckEqualInteger([FNVNexusClient guessModIdFromArchiveFilename:@"PlainMod.zip"],
                         0, @"PlainMod.zip -> 0");
    FNVCheckEqualInteger([FNVNexusClient guessModIdFromArchiveFilename:@"Some_Mod-2672-1-2-3.rar"],
                         2672, @"Some_Mod-2672-1-2-3.rar -> 2672");
    FNVCheckEqualInteger([FNVNexusClient guessModIdFromArchiveFilename:@"Mod-100.tar.gz"],
                         100, @"Mod-100.tar.gz -> 100");
    FNVCheckEqualInteger([FNVNexusClient guessModIdFromArchiveFilename:@"-2672.7z"],
                         0, @"name with no mod name before the id -> 0");
    FNVCheckEqualInteger([FNVNexusClient guessModIdFromArchiveFilename:@"Mod-abc-12.zip"],
                         12, @"Mod-abc-12.zip -> 12");
    FNVCheckEqualInteger([FNVNexusClient guessModIdFromArchiveFilename:@"Mod-000.zip"],
                         0, @"zero mod id -> 0");
    FNVCheckEqualInteger([FNVNexusClient guessModIdFromArchiveFilename:nil], 0, @"nil filename -> 0");
    FNVCheckEqualInteger([FNVNexusClient guessModIdFromArchiveFilename:@""], 0, @"empty filename -> 0");
}

#pragma mark - Version comparison

static void FNVTestVersionComparison(void) {
    FNVCheck([FNVNexusClient isRemoteVersion:@"1.10" newerThanLocal:@"1.2"],
             @"1.10 is newer than 1.2 (natural numeric)");
    FNVCheck(![FNVNexusClient isRemoteVersion:@"1.2" newerThanLocal:@"1.10"],
             @"1.2 is older than 1.10");
    FNVCheck(![FNVNexusClient isRemoteVersion:@"v2.0" newerThanLocal:@"2.0"],
             @"v2.0 equals 2.0");
    FNVCheck(![FNVNexusClient isRemoteVersion:@"2.0" newerThanLocal:@"V2.0"],
             @"2.0 equals V2.0");
    FNVCheck([FNVNexusClient isRemoteVersion:@"1.2.1" newerThanLocal:@"1.2"],
             @"1.2.1 is newer than 1.2");
    FNVCheck(![FNVNexusClient isRemoteVersion:@"1.0" newerThanLocal:@"1.0.0"],
             @"1.0 equals 1.0.0");
    FNVCheck([FNVNexusClient isRemoteVersion:@"0.9" newerThanLocal:@"1.0"] == NO,
             @"0.9 is older than 1.0");
    FNVCheck([FNVNexusClient isRemoteVersion:@"1.0" newerThanLocal:@"0.9"],
             @"1.0 is newer than 0.9");
    FNVCheck([FNVNexusClient isRemoteVersion:@"1.2-3" newerThanLocal:@"1.2"],
             @"1.2-3 is newer than 1.2");
    FNVCheck([FNVNexusClient isRemoteVersion:@"1_2_4" newerThanLocal:@"1.2.3"],
             @"1_2_4 is newer than 1.2.3");
    FNVCheck([FNVNexusClient isRemoteVersion:@"2.5" newerThanLocal:@""],
             @"a version is newer than no local version");
    FNVCheck(![FNVNexusClient isRemoteVersion:@"" newerThanLocal:@"1.0"],
             @"an empty remote version is never newer");
    FNVCheck(![FNVNexusClient isRemoteVersion:nil newerThanLocal:@"1.0"],
             @"a nil remote version is never newer");
}

#pragma mark - API key storage

static void FNVTestApiKeyStorage(NSString *configPath) {
    setenv("MACBETH_NEXUS_CONFIG", configPath.fileSystemRepresentation, 1);
    FNVCheckEqual([FNVNexusClient configFilePath], configPath,
                  @"MACBETH_NEXUS_CONFIG overrides the config path");

    [FNVNexusClient clearApiKey];
    FNVCheckEqual([FNVNexusClient apiKey], @"", @"no key is stored initially");

    NSError *error = nil;
    BOOL saved = [FNVNexusClient saveApiKey:@"  test-key-123  \n" outError:&error];
    FNVCheck(saved, @"saveApiKey: succeeds");
    FNVCheck(error == nil, @"saveApiKey: produces no error");
    FNVCheckEqual([FNVNexusClient apiKey], @"test-key-123",
                  @"apiKey round trips and is trimmed");

    struct stat info;
    int statResult = stat(configPath.fileSystemRepresentation, &info);
    FNVCheck(statResult == 0, @"config file exists on disk");
    FNVCheck((info.st_mode & 0777) == 0600, @"config file mode is 0600");

    // Re-saving must keep the restrictive mode.
    FNVCheck([FNVNexusClient saveApiKey:@"second-key" outError:NULL], @"second saveApiKey: succeeds");
    FNVCheckEqual([FNVNexusClient apiKey], @"second-key", @"apiKey reflects the second save");
    statResult = stat(configPath.fileSystemRepresentation, &info);
    FNVCheck(statResult == 0 && (info.st_mode & 0777) == 0600,
             @"config file mode stays 0600 after an update");

    [FNVNexusClient clearApiKey];
    FNVCheckEqual([FNVNexusClient apiKey], @"", @"clearApiKey: removes the stored key");
    FNVCheck(![NSFileManager.defaultManager fileExistsAtPath:configPath],
             @"clearApiKey: deletes the config file");

    // Offline guard rail: an empty key is rejected before any request is attempted.
    FNVNexusUser *user = nil;
    error = nil;
    FNVCheck(![FNVNexusClient validateApiKey:@"" outUser:&user outError:&error],
             @"validateApiKey: with an empty key fails offline");
    FNVCheck(error != nil, @"validateApiKey: with an empty key reports an error");

    // Offline guard rail: a link without a file id never reaches the network.
    FNVNxmLink *link = [FNVNexusClient parseNxmURLString:@"nxm://newvegas/mods/2672"];
    NSArray *links = nil;
    error = nil;
    FNVCheck(![FNVNexusClient fetchDownloadLinksForLink:link outLinks:&links outError:&error],
             @"fetchDownloadLinks: without a file id fails offline");
    FNVCheck(error != nil, @"fetchDownloadLinks: without a file id explains the problem");
    FNVCheck([error.localizedDescription containsString:@"file id"],
             @"fetchDownloadLinks: error mentions the missing file id");

    unsetenv("MACBETH_NEXUS_CONFIG");
}

#pragma mark - nxm:// handler preference

// The stored nexus.json as a dictionary, so the tests can assert that a write kept the other
// keys (apiKey in particular) intact.
static NSDictionary *FNVReadConfig(NSString *configPath) {
    NSData *data = [NSData dataWithContentsOfFile:configPath];
    if (data.length == 0) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [json isKindOfClass:NSDictionary.class] ? json : nil;
}

static void FNVTestNxmHandlingPreference(NSString *configPath) {
    setenv("MACBETH_NEXUS_CONFIG", configPath.fileSystemRepresentation, 1);
    [FNVNexusClient clearApiKey];

    FNVCheck([FNVNexusClient isNxmHandlingEnabled],
             @"isNxmHandlingEnabled: defaults to YES when nothing is stored");

    NSError *error = nil;
    FNVCheck([FNVNexusClient saveApiKey:@"pref-key-1" outError:&error],
             @"saveApiKey: succeeds before toggling nxm handling");
    FNVCheck([FNVNexusClient isNxmHandlingEnabled],
             @"isNxmHandlingEnabled: stays YES while only the API key is stored");

    error = nil;
    FNVCheck([FNVNexusClient setNxmHandlingEnabled:NO outError:&error],
             @"setNxmHandlingEnabled:NO succeeds");
    FNVCheck(error == nil, @"setNxmHandlingEnabled:NO produces no error");
    FNVCheck(![FNVNexusClient isNxmHandlingEnabled],
             @"nxmEnabled=NO is read back");
    FNVCheckEqual([FNVNexusClient apiKey], @"pref-key-1",
                  @"setNxmHandlingEnabled: preserves the saved apiKey");

    NSDictionary *stored = FNVReadConfig(configPath);
    FNVCheck(stored != nil, @"nxmEnabled is stored in nexus.json");
    FNVCheckEqual(stored[@"nxmEnabled"], @NO, @"nexus.json holds nxmEnabled=NO");
    FNVCheckEqual(stored[@"apiKey"], @"pref-key-1", @"nexus.json still holds the apiKey");

    struct stat info;
    int statResult = stat(configPath.fileSystemRepresentation, &info);
    FNVCheck(statResult == 0 && (info.st_mode & 0777) == 0600,
             @"nexus.json stays 0600 after writing nxmEnabled");

    // A re-read after dropping the cached state must see the persisted value.
    FNVCheck(![FNVNexusClient isNxmHandlingEnabled], @"nxmEnabled=NO survives repeated reads");

    // saveApiKey: must not clobber the preference.
    FNVCheck([FNVNexusClient saveApiKey:@"pref-key-2" outError:NULL],
             @"saveApiKey: succeeds while nxm handling is disabled");
    FNVCheck(![FNVNexusClient isNxmHandlingEnabled],
             @"saveApiKey: preserves a stored nxmEnabled=NO");
    FNVCheckEqual([FNVNexusClient apiKey], @"pref-key-2",
                  @"saveApiKey: still updates the key with nxmEnabled=NO stored");
    stored = FNVReadConfig(configPath);
    FNVCheckEqual(stored[@"nxmEnabled"], @NO, @"nexus.json keeps nxmEnabled=NO after saveApiKey:");
    statResult = stat(configPath.fileSystemRepresentation, &info);
    FNVCheck(statResult == 0 && (info.st_mode & 0777) == 0600,
             @"nexus.json stays 0600 after saveApiKey: with a stored preference");

    FNVCheck([FNVNexusClient setNxmHandlingEnabled:YES outError:NULL],
             @"setNxmHandlingEnabled:YES succeeds");
    FNVCheck([FNVNexusClient isNxmHandlingEnabled], @"nxmEnabled=YES is read back");
    FNVCheckEqual([FNVNexusClient apiKey], @"pref-key-2",
                  @"re-enabling nxm handling keeps the saved apiKey");
    stored = FNVReadConfig(configPath);
    FNVCheckEqual(stored[@"nxmEnabled"], @YES, @"nexus.json holds nxmEnabled=YES again");

    // clearApiKey: keeps the preference file alive but drops the secret.
    [FNVNexusClient clearApiKey];
    FNVCheckEqual([FNVNexusClient apiKey], @"", @"clearApiKey: removes the stored key");
    FNVCheck([FNVNexusClient isNxmHandlingEnabled],
             @"clearApiKey: keeps the stored nxmEnabled preference");
    stored = FNVReadConfig(configPath);
    FNVCheck(stored[@"apiKey"] == nil || [stored[@"apiKey"] length] == 0,
             @"clearApiKey: nexus.json no longer holds an apiKey");

    // A preference written on a fresh config file is readable again.
    [NSFileManager.defaultManager removeItemAtPath:configPath error:NULL];
    FNVCheck([FNVNexusClient setNxmHandlingEnabled:NO outError:NULL],
             @"setNxmHandlingEnabled: creates nexus.json when missing");
    FNVCheck(![FNVNexusClient isNxmHandlingEnabled], @"fresh nexus.json holds nxmEnabled=NO");
    statResult = stat(configPath.fileSystemRepresentation, &info);
    FNVCheck(statResult == 0 && (info.st_mode & 0777) == 0600,
             @"a fresh nexus.json is created with mode 0600");

    [FNVNexusClient clearApiKey];
    unsetenv("MACBETH_NEXUS_CONFIG");
}

#pragma mark - JSON parsers

static void FNVTestParsers(void) {
    NSDictionary *userJSON = @{@"user_id": @12345, @"key": @"abc", @"name": @"NexusUser",
                               @"is_premium": @YES, @"is_supporter": @NO,
                               @"email": @"user@example.com", @"profile_url": @"https://example.com"};
    NSDictionary *headers = @{@"X-RL-Daily-Remaining": @"2500",
                              @"X-RL-Hourly-Remaining": @"98",
                              @"Content-Type": @"application/json"};
    FNVNexusUser *user = [FNVNexusClient parseUserJSON:userJSON headers:headers];
    FNVCheck(user != nil, @"parseUserJSON: returns a user");
    FNVCheckEqual(user.username, @"NexusUser", @"parseUserJSON: username");
    FNVCheck(user.isPremium, @"parseUserJSON: premium flag");
    FNVCheckEqualInteger(user.dailyRemaining, 2500, @"parseUserJSON: daily remaining from headers");
    FNVCheckEqualInteger(user.hourlyRemaining, 98, @"parseUserJSON: hourly remaining from headers");

    FNVNexusUser *freeUser = [FNVNexusClient parseUserJSON:@{@"name": @"Freebie", @"is_premium": @NO}
                                                   headers:@{}];
    FNVCheck(!freeUser.isPremium, @"parseUserJSON: non-premium account");
    FNVCheckEqualInteger(freeUser.dailyRemaining, 0, @"parseUserJSON: no headers -> 0 daily");
    FNVCheckEqualInteger(freeUser.hourlyRemaining, 0, @"parseUserJSON: no headers -> 0 hourly");

    NSDictionary *modJSON = @{
        @"mod_id": @2672,
        @"domain_name": @"newvegas",
        @"name": @"Fellout",
        @"version": @"1.21R2",
        @"author": @"Silaria",
        @"summary": @"Bleak, wasteland-friendly colour grading.",
        @"status": @"published",
    };
    FNVNexusModInfo *info = [FNVNexusClient parseModInfoJSON:modJSON domain:@"newvegas"];
    FNVCheck(info != nil, @"parseModInfoJSON: returns mod info");
    FNVCheckEqualInteger(info.modId, 2672, @"parseModInfoJSON: mod id");
    FNVCheckEqual(info.domain, @"newvegas", @"parseModInfoJSON: domain");
    FNVCheckEqual(info.name, @"Fellout", @"parseModInfoJSON: name");
    FNVCheckEqual(info.version, @"1.21R2", @"parseModInfoJSON: version");
    FNVCheckEqual(info.author, @"Silaria", @"parseModInfoJSON: author");
    FNVCheckEqual(info.summary, @"Bleak, wasteland-friendly colour grading.",
                  @"parseModInfoJSON: summary");
    FNVCheckEqual(info.status, @"published", @"parseModInfoJSON: status");

    FNVNexusModInfo *partial = [FNVNexusClient parseModInfoJSON:@{@"mod_id": @7} domain:@"skyrim"];
    FNVCheck(partial != nil, @"parseModInfoJSON: tolerates missing fields");
    FNVCheckEqualInteger(partial.modId, 7, @"parseModInfoJSON: partial mod id");
    FNVCheckEqual(partial.version, @"", @"parseModInfoJSON: missing version is empty");
    FNVCheck([FNVNexusClient parseModInfoJSON:nil domain:@"skyrim"] == nil,
             @"parseModInfoJSON: nil JSON returns nil");

    NSArray *linksJSON = @[
        @{@"name": @"Fellout 1.21R2",
          @"short_name": @"Fellout",
          @"URI": @"https://supporter-files.nexus-cdn.com/12345/2672/Fellout.7z?md5=abc"},
        @{@"name": @"Main files",
          @"short_name": @"main",
          @"URI": @"https://files.nexus-cdn.com/2672/main.zip"},
    ];
    NSArray<FNVNexusDownloadLink *> *links = [FNVNexusClient parseDownloadLinksJSON:linksJSON];
    FNVCheckEqualInteger((NSInteger)links.count, 2, @"parseDownloadLinksJSON: returns both links");
    FNVCheckEqual(links.firstObject.shortName, @"Fellout", @"parseDownloadLinksJSON: short name");
    FNVCheckEqual(links.firstObject.name, @"Fellout 1.21R2", @"parseDownloadLinksJSON: name");
    FNVCheckEqual(links.firstObject.uri.absoluteString,
                  @"https://supporter-files.nexus-cdn.com/12345/2672/Fellout.7z?md5=abc",
                  @"parseDownloadLinksJSON: URI");

    NSArray *wrapped = [FNVNexusClient parseDownloadLinksJSON:@{@"download_links": linksJSON}];
    FNVCheckEqualInteger((NSInteger)wrapped.count, 2,
                         @"parseDownloadLinksJSON: accepts a download_links wrapper");

    NSArray *withBroken = [FNVNexusClient parseDownloadLinksJSON:
        @[@{@"name": @"no uri"}, @{@"URI": @42}, linksJSON.firstObject]];
    FNVCheckEqualInteger((NSInteger)withBroken.count, 1,
                         @"parseDownloadLinksJSON: skips entries without a usable URI");

    FNVCheckEqualInteger((NSInteger)[FNVNexusClient parseDownloadLinksJSON:nil].count, 0,
                         @"parseDownloadLinksJSON: nil returns an empty array");
    FNVCheckEqualInteger((NSInteger)[FNVNexusClient parseDownloadLinksJSON:@{}].count, 0,
                         @"parseDownloadLinksJSON: empty dictionary returns an empty array");
}

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"nexus-client-test-%@", NSUUID.UUID.UUIDString]];
        [NSFileManager.defaultManager createDirectoryAtPath:root
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:NULL];
        NSString *configPath = [root stringByAppendingPathComponent:@"nexus.json"];

        FNVTestDomainMapping();
        FNVTestPathsAndWebURL();
        FNVTestNxmParsing();
        FNVTestGuessModId();
        FNVTestVersionComparison();
        FNVTestApiKeyStorage(configPath);
        FNVTestNxmHandlingPreference(configPath);
        FNVTestParsers();

        [NSFileManager.defaultManager removeItemAtPath:root error:NULL];

        printf("\n%lu checks, %lu failures\n", (unsigned long)gChecks, (unsigned long)gFailures);
        if (gFailures > 0) {
            printf("FAILED\n");
            return 1;
        }
        printf("PASSED\n");
    }
    return 0;
}
