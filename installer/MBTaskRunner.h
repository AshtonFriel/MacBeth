#import <Foundation/Foundation.h>

@interface MBTaskRunner : NSObject

@property (nonatomic, readonly, assign) BOOL isRunning;
@property (nonatomic, readonly, assign) BOOL hasInteractiveInput;

@property (nonatomic, copy) void (^onOutputChunk)(NSString *chunk);
@property (nonatomic, copy) void (^onExit)(int exitCode, BOOL cancelled);

- (BOOL)launchExecutable:(NSString *)exePath
               arguments:(NSArray<NSString *> *)arguments
        workingDirectory:(NSString *)cwd
        extraEnvironment:(NSDictionary<NSString *, NSString *> *)extraEnv
                  usePTY:(BOOL)usePTY
                   error:(NSError **)error;

- (void)sendInputLine:(NSString *)line;
- (void)stop;

@end
