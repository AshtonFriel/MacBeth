#pragma once

#import <AppKit/AppKit.h>

// Native mod manager, stage 2: archive install, modlist persistence, conflict reporting,
// plugin (load order) management and the runtime VFS configuration handed to the game host.
@interface FNVModManager : NSObject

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

@end
