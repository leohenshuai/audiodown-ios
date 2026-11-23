#import "AD.h"
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>

static NSString *ADPref(NSString *k, NSString *d) {
    NSString *v = [[NSUserDefaults standardUserDefaults] stringForKey:k];
    return v.length ? v : d;
}

// ── API token 存 Keychain（不再明文存 NSUserDefaults）──
static NSString * const ADTokenService = @"com.leo.audiodown.token";
static NSString * const ADTokenAccount = @"audiodown-api-token";

static NSDictionary *ADTokenQuery(void) {
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
             (__bridge id)kSecAttrService: ADTokenService,
             (__bridge id)kSecAttrAccount: ADTokenAccount};
}
static NSString *ADKeychainTokenGet(void) {
    NSMutableDictionary *q = [ADTokenQuery() mutableCopy];
    q[(__bridge id)kSecReturnData] = @YES;
    q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) return nil;
    NSData *d = (__bridge_transfer NSData *)out;
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}
static void ADKeychainTokenSet(NSString *token) {
    if (!token.length) { SecItemDelete((__bridge CFDictionaryRef)ADTokenQuery()); return; }
    NSData *d = [token dataUsingEncoding:NSUTF8StringEncoding];
    OSStatus st = SecItemUpdate((__bridge CFDictionaryRef)ADTokenQuery(),
                                (__bridge CFDictionaryRef)@{(__bridge id)kSecValueData: d});
    if (st == errSecItemNotFound) {
        NSMutableDictionary *add = [ADTokenQuery() mutableCopy];
        add[(__bridge id)kSecValueData] = d;
        SecItemAdd((__bridge CFDictionaryRef)add, NULL);
    }
}

@implementation ADConfig
+ (instancetype)shared {
    static ADConfig *c; static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [ADConfig new]; [c load]; });
    return c;
}
- (void)load {
    _baseURL = ADPref(@"ad.base", @"https://audio.959935291.xyz:899");
    NSString *kc = ADKeychainTokenGet();
    if (kc.length) {
        _token = kc;
        // Keychain 已有值时，清掉可能残留的旧明文
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"ad.token"];
    } else {
        // 一次性迁移：旧版本把 token 明文存在 defaults 里，搬进 Keychain 后删除明文
        NSString *legacy = [[NSUserDefaults standardUserDefaults] stringForKey:@"ad.token"];
        if (legacy.length) {
            ADKeychainTokenSet(legacy);
            [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"ad.token"];
        }
        _token = legacy ?: @"";
    }
}
- (void)save {
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    [u setObject:_baseURL forKey:@"ad.base"];
    ADKeychainTokenSet(_token);
    [u removeObjectForKey:@"ad.token"];   // token 只进 Keychain，defaults 里不留明文
}
- (NSDictionary *)headers {
    NSMutableDictionary *h = [NSMutableDictionary dictionary];
    h[@"Accept"] = @"application/json";
    if (_token.length) h[@"Authorization"] = [@"Bearer " stringByAppendingString:_token];
    return h;
}
- (NSString *)url:(NSString *)path {
    NSString *b = _baseURL;
    while (b.length && [b hasSuffix:@"/"]) b = [b substringToIndex:b.length - 1];
    if (![path hasPrefix:@"/"]) path = [@"/" stringByAppendingString:path];
    return [b stringByAppendingString:path];
}
@end

// ───────────────── 模型 ─────────────────
static NSString *ADStr(id o, NSString *k) {
    if (![o isKindOfClass:NSDictionary.class]) return nil;
    id v = o[k];
    if ([v isKindOfClass:NSString.class]) return v;
    if ([v isKindOfClass:NSNumber.class]) return [v stringValue];
    return nil;
}
static double ADNum(id o, NSString *k) {
    if (![o isKindOfClass:NSDictionary.class]) return 0;
    id v = o[k];
    return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 0;
}

@implementation ADAlbum
+ (instancetype)fromJSON:(NSDictionary *)j {
    if (![j isKindOfClass:NSDictionary.class]) return nil;
    ADAlbum *a = [ADAlbum new];
    a.albumId = ADStr(j, @"albumId") ?: ADStr(j, @"id") ?: @"";
    a.title = ADStr(j, @"title") ?: ADStr(j, @"rawTitle") ?: @"未命名";
    a.cover = ADStr(j, @"cover") ?: @"";
    a.anchor = ADStr(j, @"anchorName") ?: @"";
    a.author = ADStr(j, @"author") ?: @"";
    a.reader = ADStr(j, @"reader") ?: @"";
    a.intro = ADStr(j, @"intro") ?: @"";
    a.provider = ADStr(j, @"provider") ?: @"";
    a.trackCount = (NSInteger)ADNum(j, @"trackCount");
    a.playCount = ADNum(j, @"playCount");
    a.isFinished = ADNum(j, @"isFinished") > 0;
    a.isPaid = ADNum(j, @"isPaid") > 0;
    return a.albumId.length ? a : nil;
}
- (void)encodeWithCoder:(NSCoder *)c {
    for (NSString *k in @[@"albumId", @"title", @"cover", @"anchor", @"author", @"reader", @"intro", @"provider"])
        [c encodeObject:[self valueForKey:k] forKey:k];
    [c encodeInteger:_trackCount forKey:@"trackCount"];
    [c encodeDouble:_playCount forKey:@"playCount"];
    [c encodeBool:_isFinished forKey:@"isFinished"];
    [c encodeBool:_isPaid forKey:@"isPaid"];
}
- (instancetype)initWithCoder:(NSCoder *)c {
    if ((self = [super init])) {
        for (NSString *k in @[@"albumId", @"title", @"cover", @"anchor", @"author", @"reader", @"intro", @"provider"])
            [self setValue:[c decodeObjectForKey:k] forKey:k];
        _trackCount = [c decodeIntegerForKey:@"trackCount"];
        _playCount = [c decodeDoubleForKey:@"playCount"];
        _isFinished = [c decodeBoolForKey:@"isFinished"];
        _isPaid = [c decodeBoolForKey:@"isPaid"];
    }
    return self;
}
@end

@implementation ADTrack
+ (instancetype)fromJSON:(NSDictionary *)j album:(ADAlbum *)a {
    if (![j isKindOfClass:NSDictionary.class]) return nil;
    ADTrack *t = [ADTrack new];
    t.trackId = ADStr(j, @"trackId") ?: ADStr(j, @"id") ?: @"";
    t.title = ADStr(j, @"title") ?: ADStr(j, @"trackTitle") ?: t.trackId;
    t.albumId = ADStr(j, @"albumId") ?: a.albumId;
    t.provider = ADStr(j, @"provider") ?: a.provider;
    t.index = (NSInteger)ADNum(j, @"index");
    t.duration = ADNum(j, @"duration");
    return t.trackId.length ? t : nil;
}
- (void)encodeWithCoder:(NSCoder *)c {
    [c encodeObject:_trackId forKey:@"trackId"]; [c encodeObject:_title forKey:@"title"];
    [c encodeObject:_albumId forKey:@"albumId"]; [c encodeObject:_provider forKey:@"provider"];
    [c encodeInteger:_index forKey:@"index"]; [c encodeDouble:_duration forKey:@"duration"];
}
- (instancetype)initWithCoder:(NSCoder *)c {
    if ((self = [super init])) {
        _trackId = [c decodeObjectForKey:@"trackId"]; _title = [c decodeObjectForKey:@"title"];
        _albumId = [c decodeObjectForKey:@"albumId"]; _provider = [c decodeObjectForKey:@"provider"];
        _index = [c decodeIntegerForKey:@"index"]; _duration = [c decodeDoubleForKey:@"duration"];
    }
    return self;
}
@end

// ───────────────── 存储 ─────────────────
@implementation ADStore {
    NSMutableArray<ADAlbum *> *_fav;
    NSMutableArray<ADAlbum *> *_hist;
    NSMutableDictionary<NSString *, NSNumber *> *_pos;
    NSMutableDictionary<NSString *, NSString *> *_last;
    NSMutableDictionary<NSString *, NSDictionary *> *_info;
    NSMutableSet<NSString *> *_done;
    NSMutableSet<NSString *> *_doneAlbums;
    BOOL _progressDirty;
    NSTimer *_progressTimer;
}
+ (instancetype)shared {
    static ADStore *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [ADStore new]; [s load]; });
    return s;
}
- (NSString *)path:(NSString *)n {
    NSString *d = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [d stringByAppendingPathComponent:n];
}
- (void)load {
    NSData *d1 = [NSData dataWithContentsOfFile:[self path:@"fav.dat"]];
    NSData *d2 = [NSData dataWithContentsOfFile:[self path:@"hist.dat"]];
    NSData *d3 = [NSData dataWithContentsOfFile:[self path:@"pos.dat"]];
    NSData *d4 = [NSData dataWithContentsOfFile:[self path:@"last.dat"]];
    NSSet *setA = [NSSet setWithObjects:NSMutableArray.class, NSArray.class, ADAlbum.class, NSString.class, nil];
    _fav = (d1 ? [NSKeyedUnarchiver unarchivedObjectOfClasses:setA fromData:d1 error:nil] : nil) ?: [NSMutableArray array];
    _hist = (d2 ? [NSKeyedUnarchiver unarchivedObjectOfClasses:setA fromData:d2 error:nil] : nil) ?: [NSMutableArray array];
    NSSet *setD = [NSSet setWithObjects:NSMutableDictionary.class, NSDictionary.class, NSString.class, NSNumber.class, nil];
    _pos = (d3 ? [NSKeyedUnarchiver unarchivedObjectOfClasses:setD fromData:d3 error:nil] : nil) ?: [NSMutableDictionary dictionary];
    _last = (d4 ? [NSKeyedUnarchiver unarchivedObjectOfClasses:setD fromData:d4 error:nil] : nil) ?: [NSMutableDictionary dictionary];
    NSData *d5 = [NSData dataWithContentsOfFile:[self path:@"info.dat"]];
    _info = (d5 ? [NSKeyedUnarchiver unarchivedObjectOfClasses:setD fromData:d5 error:nil] : nil) ?: [NSMutableDictionary dictionary];
    NSSet *setS = [NSSet setWithObjects:NSSet.class, NSMutableSet.class, NSString.class, nil];
    NSData *d6 = [NSData dataWithContentsOfFile:[self path:@"done.dat"]];
    NSData *d7 = [NSData dataWithContentsOfFile:[self path:@"donealbums.dat"]];
    _done = (d6 ? [NSKeyedUnarchiver unarchivedObjectOfClasses:setS fromData:d6 error:nil] : nil) ?: [NSMutableSet set];
    _doneAlbums = (d7 ? [NSKeyedUnarchiver unarchivedObjectOfClasses:setS fromData:d7 error:nil] : nil) ?: [NSMutableSet set];
}
- (void)writeObject:(id)obj toFile:(NSString *)name {
    [[NSKeyedArchiver archivedDataWithRootObject:obj requiringSecureCoding:NO error:nil] writeToFile:[self path:name] atomically:YES];
}
// 低频数据（收藏/历史/听完标记）：变更时即时落盘，只写各自的文件
- (void)saveFavorites { [self writeObject:_fav toFile:@"fav.dat"]; }
- (void)saveHistory { [self writeObject:_hist toFile:@"hist.dat"]; }
- (void)saveDone {
    [self writeObject:_done toFile:@"done.dat"];
    [self writeObject:_doneAlbums toFile:@"donealbums.dat"];
}
// 高频进度数据（pos/last/info）：只写这三个文件
- (void)saveProgress {
    _progressDirty = NO;
    [self writeObject:_pos toFile:@"pos.dat"];
    [self writeObject:_last toFile:@"last.dat"];
    [self writeObject:_info toFile:@"info.dat"];
}
// 进度防抖：播放中每 0.7s 都会更新进度，合并成最多每 10 秒落盘一次
- (void)scheduleProgressSave {
    _progressDirty = YES;
    if (_progressTimer) return;
    __weak typeof(self) w = self;
    _progressTimer = [NSTimer scheduledTimerWithTimeInterval:10 repeats:NO block:^(NSTimer *timer) {
        __strong typeof(w) self = w; if (!self) return;
        self->_progressTimer = nil;
        if (self->_progressDirty) [self saveProgress];
    }];
}
// 全量强制刷盘（退后台 applicationDidEnterBackground 调 save 时走这里）
- (void)save {
    [_progressTimer invalidate]; _progressTimer = nil;
    [self saveFavorites];
    [self saveHistory];
    [self saveProgress];
    [self saveDone];
}
- (NSArray<ADAlbum *> *)favorites { return _fav; }
- (NSArray<ADAlbum *> *)history { return _hist; }
- (BOOL)isFavorite:(NSString *)albumId {
    for (ADAlbum *a in _fav) if ([a.albumId isEqualToString:albumId]) return YES;
    return NO;
}
- (void)toggleFavorite:(ADAlbum *)a {
    ADAlbum *hit = nil;
    for (ADAlbum *x in _fav) if ([x.albumId isEqualToString:a.albumId]) { hit = x; break; }
    if (hit) [_fav removeObject:hit]; else [_fav insertObject:a atIndex:0];
    [self saveFavorites];
}
- (void)touchHistory:(ADAlbum *)a {
    ADAlbum *hit = nil;
    for (ADAlbum *x in _hist) if ([x.albumId isEqualToString:a.albumId]) { hit = x; break; }
    if (hit) [_hist removeObject:hit];
    [_hist insertObject:a atIndex:0];
    while (_hist.count > 30) [_hist removeLastObject];
    [self saveHistory];
}
- (double)positionFor:(NSString *)trackId { return trackId ? [_pos[trackId] doubleValue] : 0; }
- (BOOL)isDone:(NSString *)trackId {
    return trackId.length && [_done containsObject:trackId];
}

- (void)markDone:(NSString *)trackId album:(NSString *)albumId wholeBook:(BOOL)whole {
    BOOL changed = NO;
    if (trackId.length && ![_done containsObject:trackId]) { [_done addObject:trackId]; changed = YES; }
    if (whole && albumId.length && ![_doneAlbums containsObject:albumId]) { [_doneAlbums addObject:albumId]; changed = YES; }
    if (changed) {
        [self saveDone];
        [NSNotificationCenter.defaultCenter postNotificationName:@"ADDoneChanged" object:nil];
    }
}

- (BOOL)isAlbumDone:(NSString *)albumId {
    return albumId.length && [_doneAlbums containsObject:albumId];
}

- (void)setPosition:(double)sec for:(NSString *)trackId { if (trackId) _pos[trackId] = @(sec); [self scheduleProgressSave]; }
- (NSString *)lastTrackOf:(NSString *)albumId { return albumId ? _last[albumId] : nil; }
- (NSDictionary *)lastInfoOf:(NSString *)albumId {
    id v = albumId ? _info[albumId] : nil;
    return [v isKindOfClass:NSDictionary.class] ? v : nil;
}
- (void)setLastInfo:(NSDictionary *)info album:(NSString *)albumId {
    if (albumId && info) _info[albumId] = info;
    [self scheduleProgressSave];
}
- (void)setLastTrack:(NSString *)trackId album:(NSString *)albumId {
    if (albumId && trackId) _last[albumId] = trackId;
    [self scheduleProgressSave];
}
@end

// ───────────────── 工具 ─────────────────
// 封面 URL 标记（associated object）：cell 复用后回调赋值前校验，防串图
static char ADCoverURLKey;
static NSString *ADCoverSHA1(NSString *s) {
    NSData *in = [s dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char out[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(in.bytes, (CC_LONG)in.length, out);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", out[i]];
    return hex;
}
@implementation ADUtil
+ (UIColor *)brand { return [UIColor colorWithRed:0.973 green:0.392 blue:0.26 alpha:1]; }
+ (UIColor *)bg { return [UIColor colorWithRed:0.067 green:0.047 blue:0.035 alpha:1]; }
+ (UIColor *)card { return [UIColor colorWithWhite:1 alpha:0.07]; }
+ (UIColor *)dim { return [UIColor colorWithWhite:1 alpha:0.55]; }
+ (UILabel *)label:(NSString *)font size:(CGFloat)size color:(UIColor *)c {
    UILabel *l = [UILabel new];
    UIFont *f = font.length ? [UIFont fontWithName:font size:size] : nil;
    l.font = f ?: [UIFont systemFontOfSize:size];
    l.textColor = c;
    l.numberOfLines = 0;
    return l;
}
+ (NSString *)time:(double)sec {
    if (isnan(sec) || sec < 0) sec = 0;
    int s = (int)sec, h = s / 3600, m = (s % 3600) / 60, q = s % 60;
    if (h > 0) return [NSString stringWithFormat:@"%d:%02d:%02d", h, m, q];
    return [NSString stringWithFormat:@"%02d:%02d", m, q];
}
+ (NSString *)count:(double)n {
    if (n >= 100000000) return [NSString stringWithFormat:@"%.1f亿", n / 100000000];
    if (n >= 10000) return [NSString stringWithFormat:@"%.1f万", n / 10000];
    return [NSString stringWithFormat:@"%.0f", n];
}
+ (double)parseDuration:(NSString *)text {
    if (!text.length) return 0;
    NSString *t = [[text lowercaseString] stringByReplacingOccurrencesOfString:@" " withString:@""];
    double total = 0;
    NSScanner *sc = [NSScanner scannerWithString:t];
    while (!sc.isAtEnd) {
        double v = 0;
        if (![sc scanDouble:&v]) { sc.scanLocation = sc.scanLocation + 1; continue; }
        NSString *unit = nil;
        [sc scanCharactersFromSet:[NSCharacterSet letterCharacterSet] intoString:&unit];
        if (!unit.length) total += v * 60;              // 纯数字按分钟
        else if ([unit hasPrefix:@"h"]) total += v * 3600;
        else if ([unit hasPrefix:@"s"]) total += v;
        else total += v * 60;
    }
    return total;
}

+ (void)togglePlaceholder:(UIImageView *)iv hidden:(BOOL)h {
    for (UIView *v in iv.subviews) if (v.tag == 8801) v.hidden = h;
}

+ (NSString *)coverDir {
    static NSString *d; static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/cache/covers"];
        [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    });
    return d;
}

// 封面 URL 标记与 SHA1 文件名辅助函数定义在 ADUtil 实现之前的文件作用域
// 磁盘封面总量上限：超过约 50MB 时按修改时间从旧到新删
+ (void)trimCoverCache {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [self coverDir];
    NSMutableArray *files = [NSMutableArray array];
    unsigned long long total = 0;
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        NSString *p = [dir stringByAppendingPathComponent:name];
        NSDictionary *attr = [fm attributesOfItemAtPath:p error:nil];
        if (!attr) continue;
        total += attr.fileSize;
        [files addObject:@{@"p": p, @"d": attr.fileModificationDate ?: [NSDate distantPast], @"s": @(attr.fileSize)}];
    }
    if (total <= 50ULL * 1024 * 1024) return;
    [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"d"] compare:b[@"d"]]; }];
    for (NSDictionary *e in files) {
        if (total <= 50ULL * 1024 * 1024) break;
        if ([fm removeItemAtPath:e[@"p"] error:nil]) total -= [e[@"s"] unsignedLongLongValue];
    }
}

+ (void)cover:(UIImageView *)iv url:(NSString *)url {
    iv.contentMode = UIViewContentModeScaleAspectFill;
    iv.clipsToBounds = YES;
    iv.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    iv.image = nil;
    objc_setAssociatedObject(iv, &ADCoverURLKey, url ?: @"", OBJC_ASSOCIATION_COPY_NONATOMIC);
    if (!url.length) return;
    NSURL *u = [url hasPrefix:@"http"] ? [NSURL URLWithString:url] : [NSURL URLWithString:[[ADConfig shared] url:url]];
    if (!u) return;
    static NSCache *cache; static NSMutableDictionary *inflight; static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 400; inflight = [NSMutableDictionary dictionary]; });
    UIImage *hit = [cache objectForKey:url];
    if (hit) { iv.image = hit; [self togglePlaceholder:iv hidden:YES]; return; }
    // 磁盘文件名改用 URL 的 SHA1（旧实现用 url.hash，会碰撞串图且不稳定；旧文件会被上限清理逐步淘汰）
    NSString *path = [[self coverDir] stringByAppendingPathComponent:[ADCoverSHA1(url) stringByAppendingString:@".jpg"]];
    UIImage *disk = [UIImage imageWithContentsOfFile:path];
    if (disk) { [self togglePlaceholder:iv hidden:YES];
        [cache setObject:disk forKey:url];
        iv.image = disk;
        return;
    }
    // 同 URL 在途请求合并：后来者只登记等待，不再重复发请求
    NSMutableArray *waiters = inflight[url];
    if (waiters) { [waiters addObject:iv]; return; }
    inflight[url] = [NSMutableArray arrayWithObject:iv];
    [[[NSURLSession sharedSession] dataTaskWithURL:u completionHandler:^(NSData *data, NSURLResponse *r, NSError *e) {
        NSInteger code = [(NSHTTPURLResponse *)r statusCode];
        UIImage *img = (code >= 200 && code < 300 && data.length) ? [UIImage imageWithData:data] : nil;
        NSArray *targets = nil;
        @synchronized (inflight) { targets = [inflight[url] copy]; [inflight removeObjectForKey:url]; }
        if (!img) return;   // 状态不对或解码失败：不落盘、不赋值
        [cache setObject:img forKey:url];
        [data writeToFile:path atomically:YES];
        [self trimCoverCache];
        dispatch_async(dispatch_get_main_queue(), ^{
            for (UIImageView *v in targets) {
                // 赋值前校验标记：imageView 已被复用去显示别的 URL 时跳过
                if (![[objc_getAssociatedObject(v, &ADCoverURLKey) description] isEqualToString:url]) continue;
                v.image = img;
                [self togglePlaceholder:v hidden:YES];
            }
        });
    }] resume];
}
@end
