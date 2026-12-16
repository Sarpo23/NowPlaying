// Asks the system's Now Playing service (MediaRemote) for the current item's artwork, upcoming
// playback queue, or queue item jump. Loaded into /usr/bin/perl (see now-playing-artwork.pl):
// since macOS 15.4 MediaRemote only answers platform binaries, and perl is one.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#include <math.h>

typedef void (*GetInfoFn)(dispatch_queue_t, void (^)(NSDictionary *));
typedef void (*GetPIDFn)(dispatch_queue_t, void (^)(int));

/// The process the system's Now Playing belongs to right now, or 0 when unknown.
static int nowPlayingPID(void *lib) {
    GetPIDFn getPID = lib ? (GetPIDFn)dlsym(lib, "MRMediaRemoteGetNowPlayingApplicationPID") : NULL;
    if (!getPID) return 0;
    __block int pid = 0;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    getPID(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(int p) {
        pid = p;
        dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0) return 0;
    return pid;
}

/// True when NOWPLAYING_EXPECT_PID is set and names the app that holds Now Playing, so the
/// queue we read (or the jump we send) belongs to the player the card shows, not to, say, a
/// YouTube tab that played last.
static BOOL ownsNowPlaying(void *lib) {
    int expected = [NSProcessInfo.processInfo.environment[@"NOWPLAYING_EXPECT_PID"] intValue];
    if (expected <= 0) return NO;
    return nowPlayingPID(lib) == expected;
}

@interface NSObject (NowPlayingMediaRemote)
+ (id)localDestination;
+ (id)defaultPlaybackQueueRequest;
- (instancetype)initWithDestination:(id)dest;
- (instancetype)initWithConfiguration:(id)cfg;
- (void)setRequestPlaybackQueue:(BOOL)flag;
- (void)setPlaybackQueueRequest:(id)req;
- (void)setSingleShot:(BOOL)flag;
- (void)setLocation:(long)loc;
- (void)setLength:(long)len;
- (void)setIncludeMetadata:(BOOL)flag;
- (void)setArtworkWidth:(double)w;
- (void)setArtworkHeight:(double)h;
- (id)artwork;
- (NSData *)imageData;
- (void)performRequestWithCompletion:(void (^)(id response, NSError *err))comp;
- (void)sendCommand:(unsigned int)cmd options:(NSDictionary *)opts completion:(void (^)(id result))comp;
- (unsigned int)sendError;
- (id)error;
- (NSArray *)handlerReturnStatuses;
- (id)playbackQueue;
- (id)contentItemWithOffset:(NSUInteger)offset;
- (NSArray *)contentItems;
- (NSString *)identifier;
- (id)metadata;
- (NSString *)title;
- (NSString *)trackArtistName;
- (NSString *)albumName;
- (double)duration;
@end

static NSDictionary *fetchQueue(void) {
    Class destCls = objc_getClass("MRDestination");
    Class cfgCls  = objc_getClass("MRNowPlayingControllerConfiguration");
    Class ctrlCls = objc_getClass("MRNowPlayingController");
    Class reqCls  = objc_getClass("MRPlaybackQueueRequest");
    if (!destCls || !cfgCls || !ctrlCls || !reqCls) {
        return @{@"error": @"MediaRemote queue classes unavailable"};
    }
    id dest = [destCls localDestination];
    id cfg = [[cfgCls alloc] initWithDestination:dest];
    id pqReq = [reqCls defaultPlaybackQueueRequest];
    [pqReq setLocation:0];
    [pqReq setLength:8];
    [pqReq setIncludeMetadata:YES];
    // Small covers for the list's thumbnails (120 px JPEGs, ~10 KB each).
    if ([pqReq respondsToSelector:@selector(setArtworkWidth:)]) {
        [pqReq setArtworkWidth:120];
        [pqReq setArtworkHeight:120];
    }
    [cfg setRequestPlaybackQueue:YES];
    [cfg setPlaybackQueueRequest:pqReq];
    [cfg setSingleShot:YES];

    __attribute__((objc_precise_lifetime)) id ctrl = [[ctrlCls alloc] initWithConfiguration:cfg];
    // Filled inside the completion and only read after it signals, so a late answer (past the
    // timeout) never changes the list while it's being turned into JSON.
    __block NSArray *result = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [ctrl performRequestWithCompletion:^(id resp, NSError *err) {
        NSMutableArray *queue = [NSMutableArray array];
        id pq = [resp respondsToSelector:@selector(playbackQueue)] ? [resp playbackQueue] : nil;
        if (pq) {
            for (NSUInteger step = 1; step <= 6; step++) {
                id item = [pq respondsToSelector:@selector(contentItemWithOffset:)]
                    ? [pq contentItemWithOffset:step] : nil;
                if (!item) break;
                id meta = [item respondsToSelector:@selector(metadata)] ? [item metadata] : nil;
                NSString *title = meta && [meta respondsToSelector:@selector(title)] ? [meta title] : nil;
                if (title.length == 0) continue;
                NSString *ident = [item respondsToSelector:@selector(identifier)] ? [item identifier] : nil;
                NSString *artist = meta && [meta respondsToSelector:@selector(trackArtistName)] ? [meta trackArtistName] : nil;
                NSString *album = meta && [meta respondsToSelector:@selector(albumName)] ? [meta albumName] : nil;
                double dur = meta && [meta respondsToSelector:@selector(duration)] ? [meta duration] : 0;
                id art = [item respondsToSelector:@selector(artwork)] ? [item artwork] : nil;
                NSData *img = art && [art respondsToSelector:@selector(imageData)] ? [art imageData] : nil;
                NSString *thumb = [img isKindOfClass:NSData.class] && img.length > 0 && img.length < 200000
                    ? [img base64EncodedStringWithOptions:0] : @"";
                [queue addObject:@{
                    @"artwork": thumb,
                    @"id": ident ?: @"",
                    @"offset": @(step),
                    @"title": title,
                    @"artist": artist ?: @"",
                    @"album": album ?: @"",
                    @"duration": @((isfinite(dur) && dur > 0) ? dur : 0),
                }];
            }
        }
        result = [queue copy];
        dispatch_semaphore_signal(done);
    }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0) {
        return @{@"error": @"timeout"};
    }
    return @{@"queue": result ?: @[]};
}

static NSDictionary *playQueueItem(NSString *itemID) {
    Class destCls = objc_getClass("MRDestination");
    Class cfgCls  = objc_getClass("MRNowPlayingControllerConfiguration");
    Class ctrlCls = objc_getClass("MRNowPlayingController");
    if (!destCls || !cfgCls || !ctrlCls || itemID.length == 0) {
        return @{@"ok": @NO};
    }
    id dest = [destCls localDestination];
    id cfg = [[cfgCls alloc] initWithDestination:dest];
    [cfg setSingleShot:YES];
    __attribute__((objc_precise_lifetime)) id ctrl = [[ctrlCls alloc] initWithConfiguration:cfg];
    __block BOOL ok = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    // 131 = kMRPlayItemInPlaybackQueue
    NSDictionary *opts = @{@"kMRMediaRemoteOptionContentItemID": itemID};
    [ctrl sendCommand:131 options:opts completion:^(id result) {
        if (result) {
            unsigned int sendErr = [result respondsToSelector:@selector(sendError)] ? [result sendError] : 0;
            id errObj = [result respondsToSelector:@selector(error)] ? [result error] : nil;
            NSArray *statuses = [result respondsToSelector:@selector(handlerReturnStatuses)] ? [result handlerReturnStatuses] : nil;
            BOOL handlerOK = statuses.count == 0 || [statuses.firstObject intValue] == 0;
            ok = (sendErr == 0 && errObj == nil && handlerOK);
        }
        dispatch_semaphore_signal(done);
    }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0) {
        return @{@"ok": @NO};   // a late answer may still arrive; don't read `ok` then
    }
    return @{@"ok": @(ok)};
}

// Called by perl as an XSUB: (PerlInterpreter *, CV *). Neither is used; the mode and paths come
// from the environment, and the result goes to stdout as one JSON line.
void nowplaying_artwork_get(void *interpreter, void *cv) {
    @autoreleasepool {
        void *lib = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        NSString *mode = NSProcessInfo.processInfo.environment[@"NOWPLAYING_HELPER_MODE"];
        NSDictionary *result = nil;
        if ([mode isEqualToString:@"owner"]) {
            result = @{@"owns": @(lib ? ownsNowPlaying(lib) : NO)};
        } else if ([mode isEqualToString:@"queue"]) {
            if (!lib) result = @{@"error": @"MediaRemote unavailable"};
            else if (!ownsNowPlaying(lib)) result = @{@"error": @"other app"};
            else result = fetchQueue();
        } else if ([mode isEqualToString:@"play_item"]) {
            NSString *itemID = NSProcessInfo.processInfo.environment[@"NOWPLAYING_ITEM_ID"] ?: @"";
            result = (lib && ownsNowPlaying(lib)) ? playQueueItem(itemID) : @{@"ok": @NO};
        } else {
            NSMutableDictionary *out = [NSMutableDictionary dictionary];
            GetInfoFn getInfo = lib ? (GetInfoFn)dlsym(lib, "MRMediaRemoteGetNowPlayingInfo") : NULL;
            if (!getInfo) {
                out[@"error"] = @"MediaRemote unavailable";
            } else {
                dispatch_semaphore_t done = dispatch_semaphore_create(0);
                __block NSDictionary *info = nil;
                getInfo(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(NSDictionary *res) {
                    info = res;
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
            result = out;
        }
        NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
        if (json) {
            fwrite(json.bytes, 1, json.length, stdout);
            fputc('\n', stdout);
            fflush(stdout);
        }
    }
}
