#pragma once

#import <AppKit/AppKit.h>

// Native mod manager, stage 2: archive install, modlist persistence, conflict reporting,
// plugin (load order) management and the runtime VFS configuration handed to the game host.
// Phase 3A adds the Nexus Mods integration: nxm:// link handling, downloads and update checks.
@interface FNVModManager : NSObject

// Posted (synchronously) by +handleNxmURL:fromWindow:fallbackGameDir: while a mod manager window
// is open. object is the nxm:// NSURL, userInfo[@"gameDir"] the target game and
// userInfo[@"state"] a mutable dictionary an observing window sets handled=YES in.
extern NSString *const FNVModManagerNxmURLNotification;

// Entry point for nxm:// links (openURLs: / URL scheme handler). Routes the link to an already
// open mod manager for the same game, or installs it and opens the manager for targetGameDir.
+ (void)handleNxmURL:(NSURL *)url
          fromWindow:(NSWindow *)parentWindow
    fallbackGameDir:(NSString *)fallbackGameDir;

+ (NSURL *)defaultGameRootForGameDir:(NSString *)gameDir;
+ (NSURL *)defaultUserDirForGameDir:(NSString *)gameDir;
+ (NSURL *)modsStorageRootForGameDir:(NSString *)gameDir;

+ (void)presentFromWindow:(NSWindow *)parentWindow
                  gameDir:(NSString *)gameDir
                 gameRoot:(NSURL *)gameRoot
                  userDir:(NSURL *)userDir;

+ (void)applyVFSForGameDir:(NSString *)gameDir
                  gameRoot:(NSURL *)gameRoot
                   userDir:(NSURL *)userDir;

// Per-profile ReShade preset, persisted as "reshadePreset" in profiles/<Name>/modlist.json.
// The getter returns the absolute preset path for the active profile (@"" for Off); the setter
// accepts a bare .ini name (inside presetsDirectoryForGameDir:) or a full path.
+ (NSString *)activeReShadePresetForGameDir:(NSString *)gameDir;
+ (void)setActiveReShadePreset:(NSString *)preset forGameDir:(NSString *)gameDir;
// YES once the active profile's modlist.json carries the reshadePreset key (used by the one-time
// NSUserDefaults migration in FNVApp.m).
+ (BOOL)hasProfileReShadePresetKeyForGameDir:(NSString *)gameDir;

@end
