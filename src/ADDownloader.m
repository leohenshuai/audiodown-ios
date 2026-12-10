#import "AD.h"
#import <AVFoundation/AVFoundation.h>
#import <Network/Network.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>


@implementation ADTask
+ (BOOL)supportsSecureCoding { return YES; }
- (void)encodeWithCoder:(NSCoder *)c {
    [c encodeObject:_albumId forKey:@"albumId"]; [c encodeObject:_title forKey:@"title"];
    [c encodeObject:_cover forKey:@"cover"]; [c encodeObject:_anchor forKey:@"anchor"];
    [c encodeObject:_provider forKey:@"provider"]; [c encodeObject:_tracks forKey:@"tracks"];
    [c encodeInteger:_done forKey:@"done"]; [c encodeInteger:_failed forKey:@"failed"];
    [c encodeInteger:_state forKey:@"state"]; [c encodeInteger:_cursor forKey:@"cursor"];
    [c encodeDouble:_bytes forKey:@"bytes"];
    [c encodeObject:_replacementTrackIds forKey:@"replacementTrackIds"];
}
- (instancetype)initWithCoder:(NSCoder *)c {
    if ((self = [super init])) {
        _albumId = [c decodeObjectOfClass:NSString.class forKey:@"albumId"]; _title = [c decodeObjectOfClass:NSString.class forKey:@"title"];
        _cover = [c decodeObjectOfClass:NSString.class forKey:@"cover"]; _anchor = [c decodeObjectOfClass:NSString.class forKey:@"anchor"];
        _provider = [c decodeObjectOfClass:NSString.class forKey:@"provider"]; _tracks = [c decodeObjectOfClasses:[NSSet setWithObjects:NSArray.class, ADTrack.class, nil] forKey:@"tracks"] ?: @[];
        _done = [c decodeIntegerForKey:@"done"]; _failed = [c decodeIntegerForKey:@"failed"];
        _state = [c decodeIntegerForKey:@"state"]; _cursor = [c decodeIntegerForKey:@"cursor"];
        _bytes = [c decodeDoubleForKey:@"bytes"];
        if ([c containsValueForKey:@"replacementTrackIds"]) {
            _replacementTrackIds = [c decodeObjectOfClasses:[NSSet setWithObjects:NSSet.class, NSString.class, nil]
                                                     forKey:@"replacementTrackIds"];
        }
        if (!_replacementTrackIds) _replacementTrackIds = [NSSet set];
    }
    return self;
}
@end

@interface ADDownloader () <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSMutableArray<ADTask *> *tasks;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSURLSessionDownloadTask *current;
@property (nonatomic, strong) ADTask *runningTask;
@property (nonatomic, assign) BOOL resolving;
// 每集最多重试 2 次，避免一次网络抖动就永久跳过这一集
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *retryMap;
@property (nonatomic, assign) NSInteger waitCount;
// 队列和回调身份由主线程维护。委托队列只暂存和验证音频文件。
@property (nonatomic, copy, readwrite, nullable) NSString *currentTrackId;
@property (nonatomic, assign, readwrite) double currentWritten, currentExpected;
@property (nonatomic, strong) NSMutableSet<NSString *> *failedIds;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSData *> *resumeMap;   // 暂停/失败留下的断点数据，按 trackId 存，落盘 resume.dat
@property (nonatomic, assign) NSUInteger generation;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSURLSessionDownloadTask *> *resumeCaptures;
@property (nonatomic, strong) nw_path_monitor_t networkMonitor;
@property (nonatomic, assign) BOOL networkUnavailable;
@property (nonatomic, assign) CFTimeInterval lastProgressUpdate;
- (void)pump;
- (void)stepTask:(ADTask *)task;
- (void)expireBackgroundTime;
- (void)networkChanged:(nw_path_status_t)status;
- (void)removeStagedDownloads;
// 切后台时,一集下完到下一集开始之间要联网取地址;用后台任务把这几秒撑住
@property (nonatomic, assign) UIBackgroundTaskIdentifier bgTask;
@end

@implementation ADDownloader

+ (instancetype)shared {
    static ADDownloader *d; static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = [ADDownloader new];
        d.retryMap = [NSMutableDictionary dictionary];
        d.resumeCaptures = [NSMutableDictionary dictionary];
        NSArray *fa = [NSUserDefaults.standardUserDefaults arrayForKey:@"ad_dl_failed"];
        d.failedIds = fa ? [NSMutableSet setWithArray:fa] : [NSMutableSet set];
        d.bgTask = UIBackgroundTaskInvalid;
        [d load];
        [d loadResumeMap];
        [d removeStagedDownloads];

        // Cookie 和 Referer 继续由普通会话的原始请求携带。
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.timeoutIntervalForResource = 24 * 3600;
        d.session = [NSURLSession sessionWithConfiguration:config delegate:d delegateQueue:nil];

        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification
             object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { [d holdForBackground]; }];
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
             object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { [d pump]; }];

        d.networkMonitor = nw_path_monitor_create();
        nw_path_monitor_set_update_handler(d.networkMonitor, ^(nw_path_t path) {
            [d networkChanged:nw_path_get_status(path)];
        });
        nw_path_monitor_set_queue(d.networkMonitor, dispatch_get_main_queue());
        nw_path_monitor_start(d.networkMonitor);
    });
    return d;
}

- (NSString *)audioDir {
    NSString *d = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    d = [d stringByAppendingPathComponent:@"audio"];
    if (![NSFileManager.defaultManager fileExistsAtPath:d])
        [NSFileManager.defaultManager createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}
- (void)removeStagedDownloads {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *directory = [self audioDir];
    for (NSString *name in [fm contentsOfDirectoryAtPath:directory error:nil]) {
        if ([name hasPrefix:@".download-"]) [fm removeItemAtPath:[directory stringByAppendingPathComponent:name] error:nil];
    }
}

- (NSString *)listPath {
    NSString *d = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    return [d stringByAppendingPathComponent:@"downloads.dat"];
}
- (void)load {
    NSSet *set = [NSSet setWithObjects:NSMutableArray.class, NSArray.class, ADTask.class, ADTrack.class, NSSet.class, NSString.class, nil];
    NSData *d = [NSData dataWithContentsOfFile:[self listPath]];
    _tasks = [(d ? ADUnarchive(d, set) : nil) mutableCopy] ?: [NSMutableArray array];
    // 普通会话的任务不会跨进程存活。保留游标、下载文件和已保存的断点。
    BOOL changed = NO;
    for (ADTask *task in _tasks) {
        if (task.state == ADTaskStateRunning) {
            task.state = ADTaskStateInterrupted;
            changed = YES;
        }
    }
    if (changed) [self save];
}

- (void)holdForBackground {
    if (!self.runningTask || self.bgTask != UIBackgroundTaskInvalid) return;
    __block UIBackgroundTaskIdentifier token = UIBackgroundTaskInvalid;
    token = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"ad.dl" expirationHandler:^{
        if (token == self.bgTask) [self expireBackgroundTime];
    }];
    self.bgTask = token;
}

- (void)endBG {
    if (self.bgTask == UIBackgroundTaskInvalid) return;
    [UIApplication.sharedApplication endBackgroundTask:self.bgTask];
    self.bgTask = UIBackgroundTaskInvalid;
}

- (void)save {
    [[NSKeyedArchiver archivedDataWithRootObject:_tasks requiringSecureCoding:NO error:nil] writeToFile:[self listPath] atomically:YES];
}
- (NSString *)resumePath {
    NSString *d = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    return [d stringByAppendingPathComponent:@"resume.dat"];
}
- (void)loadResumeMap {
    NSSet *set = [NSSet setWithObjects:NSMutableDictionary.class, NSDictionary.class, NSString.class, NSData.class, nil];
    NSData *d = [NSData dataWithContentsOfFile:[self resumePath]];
    _resumeMap = [(d ? ADUnarchive(d, set) : nil) mutableCopy] ?: [NSMutableDictionary dictionary];
}
- (void)saveResumeMap {
    [[NSKeyedArchiver archivedDataWithRootObject:_resumeMap requiringSecureCoding:NO error:nil] writeToFile:[self resumePath] atomically:YES];
}
// 继续请求可以先入队，等原下载任务交回断点数据后再启动这一集。
- (void)captureResumeFor:(NSString *)trackId task:(NSURLSessionDownloadTask *)task {
    if (!task) return;
    if (!trackId.length) { [task cancel]; return; }
    self.resumeCaptures[trackId] = task;
    [task cancelByProducingResumeData:^(NSData *data) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.resumeCaptures[trackId] != task) return;
            [self.resumeCaptures removeObjectForKey:trackId];
            if (data.length) {
                self.resumeMap[trackId] = data;
                [self saveResumeMap];
            }
            ADTask *running = self.runningTask;
            if (running && [self.currentTrackId isEqualToString:trackId]) [self stepTask:running];
            else [self pump];
        });
    }];
}
- (void)notify { [NSNotificationCenter.defaultCenter postNotificationName:@"ADDownloadChanged" object:nil]; }

- (NSArray<ADTask *> *)tasks { return _tasks; }

// 按文件头判断真实格式。服务端给的多是 MP3(ID3 开头)，以前一律存成 .m4a，
// AVPlayer 按扩展名当 MP4 解析 → 本地文件打不开。
+ (NSString *)extForData:(NSData *)head {
    const unsigned char *b = head.bytes; NSUInteger n = head.length;
    if (n >= 3 && b[0] == 'I' && b[1] == 'D' && b[2] == '3') return @"mp3";
    if (n >= 2 && b[0] == 0xFF && (b[1] & 0xE0) == 0xE0) return ((b[1] & 0x06) == 0) ? @"aac" : @"mp3";   // ADTS AAC 的 layer 位为 0
    if (n >= 8 && b[4] == 'f' && b[5] == 't' && b[6] == 'y' && b[7] == 'p') return @"m4a";
    if (n >= 4 && b[0] == 'f' && b[1] == 'L' && b[2] == 'a' && b[3] == 'C') return @"flac";
    if (n >= 4 && b[0] == 'O' && b[1] == 'g' && b[2] == 'g' && b[3] == 'S') return @"ogg";
    if (n >= 12 && memcmp(b, "RIFF", 4) == 0 && memcmp(b + 8, "WAVE", 4) == 0) return @"wav";
    return nil;
}
+ (NSString *)extForFile:(NSString *)path {
    NSFileHandle *h = [NSFileHandle fileHandleForReadingAtPath:path];
    NSData *d = [h readDataUpToLength:16 error:nil];
    [h closeFile];
    return [self extForData:d];
}
- (NSArray<NSString *> *)exts { return @[@"mp3", @"m4a", @"aac", @"flac", @"ogg", @"wav"]; }
- (NSString *)pathFor:(NSString *)trackId ext:(NSString *)ext {
    return [[self audioDir] stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", trackId, ext]];
}
- (BOOL)hasLocal:(NSString *)trackId {
    return [self localURL:trackId] != nil;
}

- (void)deleteFilesFor:(NSString *)trackId {
    for (NSString *ext in [self exts]) {
        [NSFileManager.defaultManager removeItemAtPath:[self pathFor:trackId ext:ext] error:nil];
    }
}

- (void)removeLocal:(NSString *)trackId {
    if (!trackId.length) return;
    [self deleteFilesFor:trackId];
    [self notify];
}

- (NSURL *)localURL:(NSString *)trackId {
    if (!trackId.length) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *ext in [self exts]) {
        NSString *path = [self pathFor:trackId ext:ext];
        NSString *format = [ADDownloader extForFile:path];
        if (!format.length) continue;
        if (![format isEqualToString:ext]) {
            // 旧版可能把 MP3 存成 .m4a。迁移时保留已有的同格式文件。
            NSString *corrected = [self pathFor:trackId ext:format];
            if ([[ADDownloader extForFile:corrected] isEqualToString:format]) {
                return [NSURL fileURLWithPath:corrected];
            }
            if ([fm fileExistsAtPath:corrected]) {
                // 损坏的同名文件可由已识别出格式的旧文件原子替换。
                if (rename(path.fileSystemRepresentation, corrected.fileSystemRepresentation) == 0) path = corrected;
            } else if ([fm moveItemAtPath:path toPath:corrected error:nil]) {
                path = corrected;
            }
        }
        return [NSURL fileURLWithPath:path];
    }
    return nil;
}

- (void)markFailed:(NSString *)tid { if (tid.length) { [self.failedIds addObject:tid]; [self saveFailed]; } }
- (void)saveFailed { [NSUserDefaults.standardUserDefaults setObject:self.failedIds.allObjects forKey:@"ad_dl_failed"]; }
- (BOOL)isFailed:(NSString *)tid { return tid.length && [self.failedIds containsObject:tid]; }
- (double)fileSize:(NSString *)tid {
    if (!tid.length) return 0;
    NSString *path = [self localURL:tid].path;
    NSDictionary *a = path ? [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil] : nil;
    return a ? (double)a.fileSize : 0;
}
- (double)bytesForTask:(ADTask *)t { double sum = 0; for (ADTrack *x in t.tracks) sum += [self fileSize:x.trackId]; return sum; }
- (NSInteger)localCountOf:(ADTask *)t { NSInteger n = 0; for (ADTrack *x in t.tracks) if ([self hasLocal:x.trackId]) n++; return n; }
- (NSInteger)failedCountOf:(ADTask *)t { NSInteger n = 0; for (ADTrack *x in t.tracks) if ([self isFailed:x.trackId]) n++; return n; }

- (BOOL)isRunning:(ADTask *)task {
    return task && self.runningTask == task && task.state == ADTaskStateRunning;
}

- (void)stopRunningTask:(ADTask *)task keepResume:(BOOL)keepResume {
    if (self.runningTask != task || !task) return;
    self.generation += 1;
    if (keepResume) [self captureResumeFor:self.currentTrackId task:self.current];
    else [self.current cancel];
    self.current = nil;
    self.runningTask = nil;
    self.resolving = NO;
    self.waitCount = 0;
    self.currentTrackId = nil;
    self.currentWritten = self.currentExpected = 0;
    [self endBG];
}

- (void)expireBackgroundTime {
    ADTask *task = self.runningTask;
    if (task) {
        [self stopRunningTask:task keepResume:YES];
        task.state = ADTaskStateInterrupted;
        [self save];
        [self notify];
    } else [self endBG];
}

- (void)networkChanged:(nw_path_status_t)status {
    self.networkUnavailable = status != nw_path_status_satisfied;
    if (self.networkUnavailable) {
        ADTask *task = self.runningTask;
        if (task) {
            [self stopRunningTask:task keepResume:YES];
            task.state = ADTaskStateWaitingForNetwork;
        }
        for (ADTask *queued in _tasks) {
            if (queued.state == ADTaskStateQueued) queued.state = ADTaskStateWaitingForNetwork;
        }
    } else {
        for (ADTask *task in _tasks) {
            if (task.state == ADTaskStateWaitingForNetwork) task.state = ADTaskStateQueued;
        }
        [self pump];
    }
    [self save];
    [self notify];
}

- (void)resetTrack:(NSString *)trackId {
    if (!trackId.length) return;
    [self.failedIds removeObject:trackId];
    [self.retryMap removeObjectForKey:trackId];
    [self.resumeMap removeObjectForKey:trackId];
    [self.resumeCaptures removeObjectForKey:trackId];
}

- (void)recount:(ADTask *)task {
    task.done = [self localCountOf:task];
    task.failed = [self failedCountOf:task];
    task.cursor = 0;
}

- (void)removeTracks:(NSArray<NSString *> *)ids fromTask:(ADTask *)task {
    if (![_tasks containsObject:task] || !ids.count) return;
    BOOL active = task.state == ADTaskStateRunning || task.state == ADTaskStateQueued ||
                  task.state == ADTaskStateWaitingForNetwork;
    [self stopRunningTask:task keepResume:YES];
    NSSet *removed = [NSSet setWithArray:ids];
    NSMutableSet *replacements = [task.replacementTrackIds mutableCopy] ?: [NSMutableSet set];
    NSMutableArray *keep = [NSMutableArray array];
    for (ADTrack *track in task.tracks) {
        if ([removed containsObject:track.trackId]) {
            [self deleteFilesFor:track.trackId];
            [self resetTrack:track.trackId];
            [replacements removeObject:track.trackId];
        } else [keep addObject:track];
    }
    task.tracks = keep;
    task.replacementTrackIds = replacements;
    [self recount:task];
    if (!keep.count) [_tasks removeObject:task];
    else if (!task.failed && !replacements.count && task.done == (NSInteger)keep.count) task.state = ADTaskStateDone;
    else if (active) task.state = ADTaskStateQueued;
    else if (task.state == ADTaskStateDone) task.state = task.failed ? ADTaskStateFailed : ADTaskStatePaused;
    [self saveFailed]; [self saveResumeMap]; [self save]; [self notify]; [self pump];
}

- (void)redownload:(NSArray<NSString *> *)ids inTask:(ADTask *)task {
    if (![_tasks containsObject:task] || !ids.count) return;
    [self stopRunningTask:task keepResume:YES];
    NSSet *selected = [NSSet setWithArray:ids];
    NSMutableSet *replacements = [task.replacementTrackIds mutableCopy] ?: [NSMutableSet set];
    for (ADTrack *track in task.tracks) {
        if (![selected containsObject:track.trackId]) continue;
        [replacements addObject:track.trackId];
        [self resetTrack:track.trackId];   // 明确重下时从头开始，保留旧音频。
    }
    task.replacementTrackIds = replacements;
    [self recount:task];
    task.state = ADTaskStateQueued;
    [self saveFailed]; [self saveResumeMap]; [self save]; [self notify]; [self pump];
}

- (void)retryFailed:(ADTask *)task {
    if (![_tasks containsObject:task] || ![self failedCountOf:task]) return;
    [self stopRunningTask:task keepResume:YES];
    for (ADTrack *track in task.tracks) {
        [self.failedIds removeObject:track.trackId];
        [self.retryMap removeObjectForKey:track.trackId];
    }
    [self recount:task];
    task.state = ADTaskStateQueued;
    [self saveFailed]; [self save]; [self notify]; [self pump];
}

- (ADTask *)taskForAlbum:(NSString *)albumId {
    for (ADTask *t in _tasks) if ([t.albumId isEqualToString:albumId]) return t;
    return nil;
}

- (void)addAlbum:(ADAlbum *)a tracks:(NSArray<ADTrack *> *)tracks {
    if (!tracks.count) return;
    ADTask *t = [self taskForAlbum:a.albumId];
    if (!t) {
        t = [ADTask new];
        t.albumId = a.albumId; t.title = a.title; t.cover = a.cover;
        t.anchor = a.anchor; t.provider = a.provider;
        [_tasks insertObject:t atIndex:0];
    }
    [self stopRunningTask:t keepResume:YES];
    NSMutableSet *replacements = [NSMutableSet set];
    for (ADTrack *track in tracks) {
        if ([t.replacementTrackIds containsObject:track.trackId]) [replacements addObject:track.trackId];
    }
    t.replacementTrackIds = replacements;
    t.tracks = tracks;
    [self recount:t];
    t.state = ADTaskStateQueued;
    [self save];
    [self notify];
    [self pump];
}

- (void)addTracks:(ADAlbum *)a tracks:(NSArray<ADTrack *> *)list {
    if (!list.count) return;
    ADTask *t = [self taskForAlbum:a.albumId];
    if (!t) {
        [self addAlbum:a tracks:list];
        return;
    }
    NSMutableArray *merged = [t.tracks mutableCopy] ?: [NSMutableArray array];
    NSMutableSet *have = [NSMutableSet set];
    for (ADTrack *x in merged) [have addObject:x.trackId];
    BOOL added = NO;
    for (ADTrack *x in list) if (![have containsObject:x.trackId]) { [merged addObject:x]; [have addObject:x.trackId]; added = YES; }
    if (!added) { [self notify]; return; }
    t.tracks = merged;
    if (t.state == ADTaskStateDone || t.state == ADTaskStateFailed) {
        [self recount:t];
        t.state = ADTaskStateQueued;
    }
    [self save];
    [self notify];
    [self pump];
}

- (void)pauseTask:(ADTask *)task {
    if (![_tasks containsObject:task] || task.state == ADTaskStateDone) return;
    [self stopRunningTask:task keepResume:YES];
    task.state = ADTaskStatePaused;
    [self save]; [self notify]; [self pump];
}

- (void)resumeTask:(ADTask *)task {
    if (![_tasks containsObject:task]) return;
    if (task.state == ADTaskStateFailed) { [self retryFailed:task]; return; }
    if (task.state == ADTaskStateDone || task.state == ADTaskStateRunning) return;
    task.state = ADTaskStateQueued;
    [self save]; [self notify]; [self pump];
}

- (void)deleteTask:(ADTask *)task {
    if (![_tasks containsObject:task]) return;
    [self stopRunningTask:task keepResume:NO];
    for (ADTrack *track in task.tracks) {
        [self deleteFilesFor:track.trackId];
        [self resetTrack:track.trackId];
    }
    [_tasks removeObject:task];
    [self saveFailed]; [self saveResumeMap]; [self save]; [self notify]; [self pump];
}

- (void)pauseAll {
    [self stopRunningTask:self.runningTask keepResume:YES];
    for (ADTask *task in _tasks) {
        if (task.state == ADTaskStateRunning || task.state == ADTaskStateQueued ||
            task.state == ADTaskStateWaitingForNetwork) task.state = ADTaskStatePaused;
    }
    [self save]; [self notify];
}

- (void)resumeAll {
    for (ADTask *task in _tasks) {
        if (task.state == ADTaskStateFailed) {
            for (ADTrack *track in task.tracks) {
                [self.failedIds removeObject:track.trackId];
                [self.retryMap removeObjectForKey:track.trackId];
            }
            [self recount:task];
        }
        if (task.state != ADTaskStateDone && task.state != ADTaskStateRunning) task.state = ADTaskStateQueued;
    }
    [self saveFailed]; [self save]; [self notify]; [self pump];
}

- (void)pump {
    if (self.runningTask || UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) return;
    BOOL waiting = NO;
    for (ADTask *task in _tasks) {
        if (task.state != ADTaskStateQueued) continue;
        if (self.networkUnavailable) {
            task.state = ADTaskStateWaitingForNetwork;
            waiting = YES;
            continue;
        }
        self.runningTask = task;
        task.state = ADTaskStateRunning;
        [self save];
        [self stepTask:task];
        return;
    }
    if (waiting) { [self save]; [self notify]; }
}

- (NSString *)trackAtCursor:(ADTask *)task {
    return task.cursor >= 0 && task.cursor < (NSInteger)task.tracks.count ? task.tracks[task.cursor].trackId : nil;
}

- (void)scheduleStepFor:(ADTask *)task delay:(NSTimeInterval)delay {
    NSUInteger generation = self.generation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (generation == self.generation) [self stepTask:task];
    });
}

- (void)downloadFailedFor:(ADTask *)task trackId:(NSString *)trackId {
    self.waitCount = 0;
    NSInteger tries = trackId.length ? [self.retryMap[trackId] integerValue] : 2;
    if (tries < 2) {
        self.retryMap[trackId] = @(tries + 1);
        [self scheduleStepFor:task delay:1.5 * (tries + 1)];
    } else {
        if (trackId.length) {
            [self markFailed:trackId];
            [self.retryMap removeObjectForKey:trackId];
            [self.resumeMap removeObjectForKey:trackId];
            [self saveResumeMap];
        }
        task.failed += 1;
        task.cursor += 1;
        [self save];
        [self scheduleStepFor:task delay:0];
    }
    [self notify];
}

- (void)waitForNetwork:(ADTask *)task {
    [self stopRunningTask:task keepResume:YES];
    task.state = ADTaskStateWaitingForNetwork;
    [self save]; [self notify]; [self pump];
}

- (void)stepTask:(ADTask *)task {
    if (![self isRunning:task] || self.resolving || self.current) return;
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground &&
        self.bgTask == UIBackgroundTaskInvalid) {
        [self expireBackgroundTime];
        return;
    }

    task.cursor = MAX(0, task.cursor);
    while (task.cursor < (NSInteger)task.tracks.count) {
        NSString *trackId = [self trackAtCursor:task];
        if (trackId.length && ![self isFailed:trackId] &&
            ([task.replacementTrackIds containsObject:trackId] || ![self localURL:trackId])) break;
        task.cursor += 1;
    }
    if (task.cursor >= (NSInteger)task.tracks.count) {
        [self stopRunningTask:task keepResume:NO];
        task.done = [self localCountOf:task];
        task.failed = [self failedCountOf:task];
        task.state = task.failed ? ADTaskStateFailed : ADTaskStateDone;
        [self save]; [self notify]; [self pump];
        return;
    }

    ADTrack *track = task.tracks[task.cursor];
    NSString *trackId = track.trackId;
    self.currentTrackId = trackId;
    self.currentWritten = self.currentExpected = 0;
    if (self.networkUnavailable) { [self waitForNetwork:task]; return; }
    if (self.resumeCaptures[trackId]) { [self notify]; return; }

    NSData *data = self.resumeMap[trackId];
    if (data.length) {
        [self.resumeMap removeObjectForKey:trackId];
        [self saveResumeMap];
        self.current = [self.session downloadTaskWithResumeData:data];
        if (self.current) {
            self.current.taskDescription = trackId;
            [self.current resume];
            [self notify];
            return;
        }
    }

    self.resolving = YES;
    NSUInteger generation = self.generation;
    [self notify];
    [[ADApi shared] playURLOf:track done:^(NSString *url, NSDictionary *headers, NSString *error) {
        if (generation != self.generation || ![self isRunning:task] ||
            ![[self trackAtCursor:task] isEqualToString:trackId]) return;
        self.resolving = NO;
        if (self.networkUnavailable || [error isEqualToString:@"网络未连接"]) {
            [self waitForNetwork:task];
            return;
        }
        NSURL *source = url.length ? [NSURL URLWithString:url] : nil;
        NSString *scheme = source.scheme.lowercaseString;
        if (!source.host.length || !([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"])) {
            [self downloadFailedFor:task trackId:trackId];
            return;
        }
        if ([error isEqualToString:@"WAIT"] && ++self.waitCount <= 60) {
            [self scheduleStepFor:task delay:2];
            return;
        }
        if ([error isEqualToString:@"WAIT"]) {
            self.retryMap[trackId] = @2;
            [self downloadFailedFor:task trackId:trackId];
            return;
        }
        self.waitCount = 0;
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:source];
        [headers enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
            if ([value isKindOfClass:NSString.class] && [value length]) [request setValue:value forHTTPHeaderField:key];
        }];
        self.current = [self.session downloadTaskWithRequest:request];
        self.current.taskDescription = trackId;
        [self.current resume];
        [self notify];
    }];
}

- (BOOL)matchesDownload:(NSURLSessionTask *)download {
    return download == self.current && [self isRunning:self.runningTask] &&
           [download.taskDescription isEqualToString:self.currentTrackId] &&
           [download.taskDescription isEqualToString:[self trackAtCursor:self.runningTask]];
}

- (BOOL)response:(NSHTTPURLResponse *)response matchesSize:(unsigned long long)size {
    if (!size) return NO;
    if (response.statusCode == 206) {
        // 续传交给委托的文件必须是已拼好的整集，不能把仅剩的那段保存为完整文件。
        NSString *range = [response valueForHTTPHeaderField:@"Content-Range"];
        unsigned long long first = 0, last = 0, total = 0;
        return range.length && sscanf(range.UTF8String, "bytes %llu-%llu/%llu", &first, &last, &total) == 3 &&
               first <= last && last < total && last + 1 == total && total == size;
    }
    if (response.statusCode != 200) return NO;
    NSString *encoding = [response valueForHTTPHeaderField:@"Content-Encoding"];
    long long expected = response.expectedContentLength;
    return expected < 0 || (encoding.length && [encoding caseInsensitiveCompare:@"identity"] != NSOrderedSame) ||
           (unsigned long long)expected == size;
}

- (BOOL)canReadAudio:(NSURL *)url error:(NSError **)error {
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:url error:error];
    if (!file || file.length <= 0) return NO;
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:1024];
    return buffer && [file readIntoBuffer:buffer error:error] && buffer.frameLength > 0;
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)download didFinishDownloadingToURL:(NSURL *)location {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSHTTPURLResponse *response = [download.response isKindOfClass:NSHTTPURLResponse.class] ? (id)download.response : nil;
    NSDictionary *attributes = [fm attributesOfItemAtPath:location.path error:nil];
    NSString *format = [self response:response matchesSize:attributes.fileSize] ? [ADDownloader extForFile:location.path] : nil;
    NSURL *staged = nil;
    if (format.length) {
        // URLSession 的临时文件只在这个回调内有效。暂存到目标目录，保证最终 rename 同卷。
        NSString *name = [NSString stringWithFormat:@".download-%@.%@", NSUUID.UUID.UUIDString, format];
        NSURL *candidate = [NSURL fileURLWithPath:[[self audioDir] stringByAppendingPathComponent:name]];
        NSError *error = nil;
        if ([fm copyItemAtURL:location toURL:candidate error:&error] && [self canReadAudio:candidate error:&error]) {
            staged = candidate;
        } else {
            [fm removeItemAtURL:candidate error:nil];
            ADLogWarn(@"DL", @"暂存或音频验证失败 %@：%@", download.taskDescription, error.localizedDescription ?: @"无法读取音频帧");
        }
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self matchesDownload:download]) {
            if (staged) [fm removeItemAtURL:staged error:nil];
            return;
        }
        ADTask *task = self.runningTask;
        NSString *trackId = download.taskDescription;
        self.current = nil;
        if (!staged) {
            ADLogWarn(@"DL", @"下载响应无效 %@：HTTP %ld，%llu 字节，%@", trackId,
                      (long)response.statusCode, attributes.fileSize, response.MIMEType ?: @"");
            [self downloadFailedFor:task trackId:trackId];
            return;
        }

        BOOL hadLocal = [self hasLocal:trackId];
        NSString *destination = [self pathFor:trackId ext:format];
        if (rename(staged.path.fileSystemRepresentation, destination.fileSystemRepresentation) != 0) {
            int code = errno;
            [fm removeItemAtURL:staged error:nil];
            ADLogError(@"DL", @"替换音频文件失败 %@：errno %d", trackId, code);
            [self downloadFailedFor:task trackId:trackId];
            return;
        }

        for (NSString *ext in [self exts]) {
            if (![ext isEqualToString:format]) [fm removeItemAtPath:[self pathFor:trackId ext:ext] error:nil];
        }
        NSMutableSet *replacements = [task.replacementTrackIds mutableCopy];
        [replacements removeObject:trackId];
        task.replacementTrackIds = replacements;
        [self resetTrack:trackId];
        [self saveFailed];
        [self saveResumeMap];
        self.currentTrackId = nil;
        self.currentWritten = self.currentExpected = 0;
        task.cursor += 1;
        if (!hadLocal) task.done += 1;
        [self save]; [self notify];
        [self stepTask:task];
    });
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)download didCompleteWithError:(NSError *)error {
    if (!error) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self matchesDownload:download]) return;
        ADTask *task = self.runningTask;
        NSString *trackId = download.taskDescription;
        self.current = nil;
        NSData *data = error.userInfo[NSURLSessionDownloadTaskResumeData];
        if (data.length) {
            self.resumeMap[trackId] = data;
            [self saveResumeMap];
        }
        ADLogWarn(@"DL", @"下载中断 %@：%@", trackId, error.localizedDescription);
        if (self.networkUnavailable ||
            ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorNotConnectedToInternet)) {
            [self waitForNetwork:task];
        } else {
            [self downloadFailedFor:task trackId:trackId];
        }
    });
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)download didWriteData:(int64_t)written
 totalBytesWritten:(int64_t)total totalBytesExpectedToWrite:(int64_t)expected {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self matchesDownload:download]) return;
        self.runningTask.bytes = (double)total;
        self.currentWritten = (double)total;
        self.currentExpected = (double)expected;
        CFTimeInterval now = CACurrentMediaTime();
        if (now - self.lastProgressUpdate >= 0.4) {
            self.lastProgressUpdate = now;
            [self notify];
        }
    });
}
@end
