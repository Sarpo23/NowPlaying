// Asks the system's Now Playing service (MediaRemote) for the current item and writes its
// artwork to a file. Loaded into /usr/bin/perl (see now-playing-artwork.pl): since macOS 15.4
// MediaRemote only answers platform binaries, and perl is one.
#import <Foundation/Foundation.h>
#import <dlfcn.h>

typedef void (*GetInfoFn)(dispatch_queue_t, void (^)(NSDictionary *));

// Called by perl as an XSUB: (PerlInterpreter *, CV *). Neither is used; the output path comes
// from the environment, and the result goes to stdout as one JSON line.
void nowplaying_artwork_get(void *interpreter, void *cv) {
    @autoreleasepool {
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        void *lib = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        GetInfoFn getInfo = lib ? (GetInfoFn)dlsym(lib, "MRMediaRemoteGetNowPlayingInfo") : NULL;
        if (!getInfo) {
            out[@"error"] = @"MediaRemote unavailable";
        } else {
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            __block NSDictionary *info = nil;
            getInfo(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(NSDictionary *result) {
                info = result;
                dispatch_semaphore_signal(done);
            });
            if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0) {
                out[@"error"] = @"timeout";
            } else {
                NSString *title = info[@"kMRMediaRemoteNowPlayingInfoTitle"];
                NSString *artist = info[@"kMRMediaRemoteNowPlayingInfoArtist"];
                NSData *artwork = info[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
                if ([title isKindOfClass:NSString.class]) out[@"title"] = title;
                if ([artist isKindOfClass:NSString.class]) out[@"artist"] = artist;
                NSString *path = NSProcessInfo.processInfo.environment[@"NOWPLAYING_ARTWORK_OUT"];
                NSUInteger artworkBytes = [artwork isKindOfClass:NSData.class] ? artwork.length : 0;
                BOOL wrote = NO;
                if (artworkBytes > 0 && path.length > 0) {
                    wrote = [artwork writeToFile:path atomically:NO];
                }
                out[@"artwork"] = @(wrote);
                out[@"artworkBytes"] = @(artworkBytes);
            }
        }
        NSData *json = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
        if (json) {
            fwrite(json.bytes, 1, json.length, stdout);
            fputc('\n', stdout);
            fflush(stdout);
        }
    }
}
