#import "AD.h"
#import <AVFoundation/AVFoundation.h>


@implementation ADTask
- (void)encodeWithCoder:(NSCoder *)c {
    [c encodeObject:_albumId forKey:@"albumId"]; [c encodeObject:_title forKey:@"title"];
    [c encodeObject:_cover forKey:@"cover"]; [c encodeObject:_anchor forKey:@"anchor"];
    [c encodeObject:_provider forKey:@"provider"]; [c encodeObject:_tracks forKey:@"tracks"];
    [c encodeInteger:_done forKey:@"done"]; [c encodeInteger:_failed forKey:@"failed"];
    [c encodeInteger:_state forKey:@"state"]; [c encodeInteger:_cursor forKey:@"cursor"];
    [c encodeDouble:_bytes forKey:@"bytes"];
}
- (instancetype)initWithCoder:(NSCoder *)c {
    if ((self = [super init])) {
        _albumId = [c decodeObjectForKey:@"albumId"]; _title = [c decodeObjectForKey:@"title"];
        _cover = [c decodeObjectForKey:@"cover"]; _anchor = [c decodeObjectForKey:@"anchor"];
        _provider = [c decodeObjectForKey:@"provider"]; _tracks = [c decodeObjectForKey:@"tracks"] ?: @[];
        _done = [c decodeIntegerForKey:@"done"]; _failed = [c decodeIntegerForKey:@"failed"];
        _state = [c decodeIntegerForKey:@"state"]; _cursor = [c decodeIntegerForKey:@"cursor"];
        _bytes = [c decodeDoubleForKey:@"bytes"];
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
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSData *> *resumeDataByTrack;
@end

@implementation ADDownloader

+ (instancetype)shared {
    static ADDownloader *d; static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = [ADDownloader new];
        [d load];
        [d loadResumeData];
        // 后台会话：App 被挂起时下载可继续；注意后台会话的 delegate 回调会在 App 被唤醒时补发，
        // 任务状态机仍以 runningTask 为准，系统级任务恢复（杀进程后接管未完成任务）未做全量对账，见 PR 说明。
        NSURLSessionConfiguration *c = [NSURLSessionConfiguration backgroundSessionConfigurationWithIdentifier:@"com.leo.audiodown.downloads"];
        c.sessionSendsLaunchEvents = YES;
        d.session = [NSURLSession sessionWithConfiguration:c delegate:d delegateQueue:nil];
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
- (NSString *)listPath {
    NSString *d = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    return [d stringByAppendingPathComponent:@"downloads.dat"];
}
- (NSString *)resumePath {
    NSString *d = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    return [d stringByAppendingPathComponent:@"downloads-resume.dat"];
}
- (void)loadResumeData {
    NSSet *set = [NSSet setWithObjects:NSMutableDictionary.class, NSDictionary.class, NSString.class, NSData.class, nil];
    NSData *d = [NSData dataWithContentsOfFile:[self resumePath]];
    _resumeDataByTrack = (d ? [NSKeyedUnarchiver unarchivedObjectOfClasses:set fromData:d error:nil] : nil) ?: [NSMutableDictionary dictionary];
}
- (void)saveResumeData {
    [[NSKeyedArchiver archivedDataWithRootObject:_resumeDataByTrack requiringSecureCoding:NO error:nil] writeToFile:[self resumePath] atomically:YES];
}
- (void)storeResumeData:(NSData *)data forTrack:(NSString *)trackId {
    if (!data.length || !trackId.length) return;
    self.resumeDataByTrack[trackId] = data;
    [self saveResumeData];
}
- (void)load {
    NSSet *set = [NSSet setWithObjects:NSMutableArray.class, NSArray.class, ADTask.class, ADTrack.class, NSString.class, nil];
    NSData *d = [NSData dataWithContentsOfFile:[self listPath]];
    _tasks = (d ? [NSKeyedUnarchiver unarchivedObjectOfClasses:set fromData:d error:nil] : nil) ?: [NSMutableArray array];
    for (ADTask *t in _tasks) if (t.state == ADTaskStateRunning) t.state = ADTaskStatePaused;
}
- (void)save {
    [[NSKeyedArchiver archivedDataWithRootObject:_tasks requiringSecureCoding:NO error:nil] writeToFile:[self listPath] atomically:YES];
}
- (void)notify { [NSNotificationCenter.defaultCenter postNotificationName:@"ADDownloadChanged" object:nil]; }

- (NSArray<ADTask *> *)tasks { return _tasks; }

- (NSString *)fileFor:(NSString *)trackId {
    return [[self audioDir] stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.m4a", trackId]];
}
- (BOOL)hasLocal:(NSString *)trackId {
    return trackId && [NSFileManager.defaultManager fileExistsAtPath:[self fileFor:trackId]];
}
- (void)removeLocal:(NSString *)trackId {
    if (!trackId.length) return;
    NSString *p = [self fileFor:trackId];
    if ([NSFileManager.defaultManager fileExistsAtPath:p]) [NSFileManager.defaultManager removeItemAtPath:p error:nil];
    [self notify];
}

- (NSURL *)localURL:(NSString *)trackId {
    return [self hasLocal:trackId] ? [NSURL fileURLWithPath:[self fileFor:trackId]] : nil;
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
    t.tracks = tracks;
    t.done = 0; t.failed = 0; t.cursor = 0;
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
    if (t.state == ADTaskStateDone || t.state == ADTaskStateFailed) t.state = ADTaskStateQueued;
    [self save];
    [self notify];
    [self pump];
}

- (void)pauseTask:(ADTask *)t {
    if (!t) return;
    if (t == self.runningTask) {
        NSURLSessionDownloadTask *cur = self.current;
        NSString *tid = cur.taskDescription;
        self.current = nil;
        self.runningTask = nil;
        self.resolving = NO;
        // 暂停时保留断点数据，继续时优先续传而不是从零下载
        __weak typeof(self) w = self;
        [cur cancelByProducingResumeData:^(NSData *resumeData) {
            __strong typeof(w) self = w; if (!self) return;
            [self storeResumeData:resumeData forTrack:tid];
        }];
    }
    if (t.state != ADTaskStateDone) t.state = ADTaskStatePaused;
    [self save]; [self notify];
}
- (void)resumeTask:(ADTask *)t {
    if (!t || t.state == ADTaskStateDone) return;
    t.state = ADTaskStateQueued;
    [self save]; [self notify];
    [self pump];
}
- (void)deleteTask:(ADTask *)t {
    [self pauseTask:t];
    for (ADTrack *tr in t.tracks) {
        NSString *p = [self fileFor:tr.trackId];
        if ([NSFileManager.defaultManager fileExistsAtPath:p]) [NSFileManager.defaultManager removeItemAtPath:p error:nil];
    }
    for (ADTrack *tr in t.tracks) [self.resumeDataByTrack removeObjectForKey:tr.trackId];
    [self saveResumeData];
    [_tasks removeObject:t];
    [self save]; [self notify];
    [self pump];
}
- (void)pauseAll {
    for (ADTask *t in _tasks) if (t.state == ADTaskStateRunning || t.state == ADTaskStateQueued) t.state = ADTaskStatePaused;
    NSURLSessionDownloadTask *cur = self.current;
    NSString *tid = cur.taskDescription;
    self.current = nil; self.runningTask = nil; self.resolving = NO;
    __weak typeof(self) w = self;
    [cur cancelByProducingResumeData:^(NSData *resumeData) {
        __strong typeof(w) self = w; if (!self) return;
        [self storeResumeData:resumeData forTrack:tid];
    }];
    [self save]; [self notify];
}
- (void)resumeAll {
    for (ADTask *t in _tasks) if (t.state == ADTaskStatePaused || t.state == ADTaskStateFailed) t.state = ADTaskStateQueued;
    [self save]; [self notify]; [self pump];
}

- (void)pump {
    if (self.runningTask) return;
    ADTask *next = nil;
    for (ADTask *t in _tasks) if (t.state == ADTaskStateQueued) { next = t; break; }
    if (!next) return;
    self.runningTask = next;
    next.state = ADTaskStateRunning;
    [self stepTask:next];
}

- (void)stepTask:(ADTask *)t {
    if (t.state != ADTaskStateRunning) { self.runningTask = nil; [self pump]; return; }
    if (t.cursor >= (NSInteger)t.tracks.count) {
        t.state = t.failed ? ADTaskStateFailed : ADTaskStateDone;
        self.runningTask = nil;
        [self save]; [self notify];
        [self pump];
        return;
    }
    ADTrack *tr = t.tracks[t.cursor];
    if ([self hasLocal:tr.trackId]) {
        t.done += 1; t.cursor += 1;
        [self save]; [self notify];
        dispatch_async(dispatch_get_main_queue(), ^{ [self stepTask:t]; });
        return;
    }
    if (self.resolving) return;
    self.resolving = YES;
    __weak typeof(self) w = self;
    [[ADApi shared] playURLOf:tr done:^(NSString *url, NSDictionary *headers, NSString *err) {
        __strong typeof(w) self = w; if (!self) return;
        self.resolving = NO;
        if (!url) {
            t.failed += 1; t.cursor += 1;
            [self save]; [self notify];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self stepTask:t]; });
            return;
        }
        if ([err isEqualToString:@"WAIT"]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self stepTask:t]; });
            return;
        }
        NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
        [headers enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *s) {
            if ([v isKindOfClass:NSString.class] && [v length]) [r setValue:v forHTTPHeaderField:k];
        }];
        NSData *resumeData = self.resumeDataByTrack[tr.trackId];
        if (resumeData.length) {
            [self.resumeDataByTrack removeObjectForKey:tr.trackId];
            [self saveResumeData];
            self.current = [self.session downloadTaskWithResumeData:resumeData];
        } else {
            self.current = [self.session downloadTaskWithRequest:r];
        }
        self.current.taskDescription = tr.trackId;
        [self.current resume];
        [self notify];
    }];
}

- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)task didFinishDownloadingToURL:(NSURL *)location {
    NSString *tid = task.taskDescription;
    // 校验：非 2xx 或文件过小（错误页/截断）一律计失败，不把错误内容落盘成音频
    NSInteger code = [(NSHTTPURLResponse *)task.response statusCode];
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:location.path error:nil];
    BOOL ok = (code >= 200 && code < 300) && attrs.fileSize >= 40000;
    if (!ok) {
        ADTask *ft = self.runningTask;
        if (!ft) { for (ADTask *x in _tasks) if (x.state == ADTaskStateRunning) { ft = x; break; } }
        __weak typeof(self) wf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(wf) self = wf; if (!self) return;
            if (ft) { ft.failed += 1; ft.cursor += 1; }
            self.current = nil;
            [self save]; [self notify];
            if (ft) [self stepTask:ft];
        });
        return;
    }
    NSString *dst = [self fileFor:tid];
    [NSFileManager.defaultManager removeItemAtPath:dst error:nil];
    [[NSFileManager defaultManager] copyItemAtPath:location.path toPath:dst error:nil];
    ADTask *t = self.runningTask;
    if (!t) { for (ADTask *x in _tasks) if (x.state == ADTaskStateRunning) { t = x; break; } }
    __weak typeof(self) w = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(w) self = w; if (!self) return;
        if (t) { t.done += 1; t.cursor += 1; }
        self.current = nil;
        [self save]; [self notify];
        if (t) [self stepTask:t];
    });
}

- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (!error) return;
    NSData *rd = error.userInfo[NSURLSessionDownloadTaskResumeData];
    if (rd.length && task.taskDescription.length) [self storeResumeData:rd forTrack:task.taskDescription];
    __weak typeof(self) w = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(w) self = w; if (!self) return;
        ADTask *t = self.runningTask;
        if (t && t.state == ADTaskStateRunning) {
            t.failed += 1; t.cursor += 1;
            self.current = nil;
            [self save]; [self notify];
            [self stepTask:t];
        }
    });
}

- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)task didWriteData:(int64_t)written totalBytesWritten:(int64_t)total totalBytesExpectedToWrite:(int64_t)expected {
    self.runningTask.bytes = (double)total;
    static NSDate *last; static dispatch_once_t once;
    dispatch_once(&once, ^{ last = [NSDate date]; });
    if ([[NSDate date] timeIntervalSinceDate:last] > 0.4) {
        last = [NSDate date];
        dispatch_async(dispatch_get_main_queue(), ^{ [self notify]; });
    }
}
@end
