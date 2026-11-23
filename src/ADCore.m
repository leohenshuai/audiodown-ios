#import "AD.h"
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>

static NSString *ADPref(NSString *k, NSString *d) {
    NSString *v = [[NSUserDefaults standardUserDefaults] stringForKey:k];
    return v.length ? v : d;
}

// ───────────────── 凭据（Keychain）─────────────────
// token / 网页账号 / 密码只存 Keychain（SecItem 写法照 ADUpdater），不再落 NSUserDefaults 明文。
static NSString *const ADConfigService = @"com.leo.audiodown.config";
static NSString *ADKeychainGet(NSString *account) {
    NSDictionary *q = @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                        (__bridge id)kSecAttrService: ADConfigService, (__bridge id)kSecAttrAccount: account,
                        (__bridge id)kSecReturnData: @YES, (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne};
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) return nil;
    NSData *d = (__bridge_transfer NSData *)out;
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}
static void ADKeychainSet(NSString *account, NSString *value) {
    NSDictionary *base = @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                           (__bridge id)kSecAttrService: ADConfigService, (__bridge id)kSecAttrAccount: account};
    SecItemDelete((__bridge CFDictionaryRef)base);
    if (!value.length) return;
    NSMutableDictionary *add = [base mutableCopy];
    add[(__bridge id)kSecValueData] = [value dataUsingEncoding:NSUTF8StringEncoding];
    add[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlock;
    SecItemAdd((__bridge CFDictionaryRef)add, NULL);
}
// 先读 Keychain；没有就把 NSUserDefaults 里的旧明文搬过去并删掉明文键（一次性迁移，老版本升级不丢登录）
static NSString *ADCredential(NSString *account, NSString *legacyKey) {
    NSString *v = ADKeychainGet(account);
    if (v) return v;
    NSString *old = [[NSUserDefaults standardUserDefaults] stringForKey:legacyKey];
    if (old.length) {
        ADKeychainSet(account, old);
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:legacyKey];
        return old;
    }
    return @"";
}

@implementation ADConfig
+ (instancetype)shared {
    static ADConfig *c; static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [ADConfig new]; [c load]; });
    return c;
}
- (void)load {
    _baseURL = ADPref(@"ad.base", @"https://audio.959935291.xyz:899");
    _token = ADCredential(@"token", @"ad.token");
    _username = ADCredential(@"user", @"ad.user");
    _password = ADCredential(@"pass", @"ad.pass");
}
- (void)save {
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    [u setObject:_baseURL forKey:@"ad.base"];   // baseURL 非敏感，留在 defaults
    ADKeychainSet(@"token", _token);
    ADKeychainSet(@"user", _username);
    ADKeychainSet(@"pass", _password);
    // 防御：清掉历史明文键，避免旧数据/备份还原把明文又带回来
    [u removeObjectForKey:@"ad.token"];
    [u removeObjectForKey:@"ad.user"];
    [u removeObjectForKey:@"ad.pass"];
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

id ADUnarchive(NSData *data, NSSet *classes) {
    if (!data.length) return nil;
    NSError *e = nil;
    id obj = [NSKeyedUnarchiver unarchivedObjectOfClasses:classes fromData:data error:&e];
    if (obj) return obj;
    NSLog(@"[AD] secure unarchive failed: %@", e);
    @try {
        NSKeyedUnarchiver *u = [[NSKeyedUnarchiver alloc] initForReadingFromData:data error:&e];
        u.requiresSecureCoding = NO;
        obj = [u decodeObjectForKey:NSKeyedArchiveRootObjectKey];
        [u finishDecoding];
    } @catch (NSException *x) { obj = nil; }
    return obj;
}

@implementation ADAlbum
+ (BOOL)supportsSecureCoding { return YES; }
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
            [self setValue:[c decodeObjectOfClass:NSString.class forKey:k] forKey:k];
        _trackCount = [c decodeIntegerForKey:@"trackCount"];
        _playCount = [c decodeDoubleForKey:@"playCount"];
        _isFinished = [c decodeBoolForKey:@"isFinished"];
        _isPaid = [c decodeBoolForKey:@"isPaid"];
    }
    return self;
}
@end

@implementation ADTrack
+ (BOOL)supportsSecureCoding { return YES; }
- (void)encodeWithCoder:(NSCoder *)c {
    [c encodeObject:_trackId forKey:@"trackId"]; [c encodeObject:_title forKey:@"title"];
    [c encodeObject:_albumId forKey:@"albumId"]; [c encodeObject:_provider forKey:@"provider"];
    [c encodeInteger:_index forKey:@"index"]; [c encodeDouble:_duration forKey:@"duration"];
}
- (instancetype)initWithCoder:(NSCoder *)c {
    if ((self = [super init])) {
        _trackId = [c decodeObjectOfClass:NSString.class forKey:@"trackId"] ?: @"";
        _title = [c decodeObjectOfClass:NSString.class forKey:@"title"] ?: @"";
        _albumId = [c decodeObjectOfClass:NSString.class forKey:@"albumId"];
        _provider = [c decodeObjectOfClass:NSString.class forKey:@"provider"];
        _index = [c decodeIntegerForKey:@"index"]; _duration = [c decodeDoubleForKey:@"duration"];
    }
    return self;
}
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
    NSMutableArray<ADAlbum *> *_want;
    NSMutableSet<NSString *> *_pin;
    NSMutableArray<NSDictionary *> *_bm;
    NSMutableDictionary<NSString *, NSDictionary *> *_skip;   // albumId → @{@"h":@(片头秒), @"t":@(片尾秒)}
    NSTimer *_progressTimer;                                  // 进度类数据防抖落盘
    BOOL _posDirty, _lastDirty, _infoDirty;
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
    // 读不出来的存档先备份成 .bad，避免下一次保存把原文件覆盖掉
    for (NSString *n in @[@"fav.dat", @"hist.dat", @"want.dat"]) {
        NSData *raw = [NSData dataWithContentsOfFile:[self path:n]];
        if (raw.length && !ADUnarchive(raw, [NSSet setWithObjects:NSMutableArray.class, NSArray.class, ADAlbum.class, NSString.class, nil])) {
            [raw writeToFile:[[self path:n] stringByAppendingString:@".bad"] atomically:YES];
        }
    }
    NSData *d1 = [NSData dataWithContentsOfFile:[self path:@"fav.dat"]];
    NSData *d2 = [NSData dataWithContentsOfFile:[self path:@"hist.dat"]];
    NSData *d3 = [NSData dataWithContentsOfFile:[self path:@"pos.dat"]];
    NSData *d4 = [NSData dataWithContentsOfFile:[self path:@"last.dat"]];
    NSSet *setA = [NSSet setWithObjects:NSMutableArray.class, NSArray.class, ADAlbum.class, NSString.class, nil];
    _fav = (d1 ? ADUnarchive(d1, setA) : nil) ?: [NSMutableArray array];
    _hist = (d2 ? ADUnarchive(d2, setA) : nil) ?: [NSMutableArray array];
    NSSet *setD = [NSSet setWithObjects:NSMutableDictionary.class, NSDictionary.class, NSString.class, NSNumber.class, nil];
    _pos = (d3 ? ADUnarchive(d3, setD) : nil) ?: [NSMutableDictionary dictionary];
    _last = (d4 ? ADUnarchive(d4, setD) : nil) ?: [NSMutableDictionary dictionary];
    NSData *d5 = [NSData dataWithContentsOfFile:[self path:@"info.dat"]];
    _info = (d5 ? ADUnarchive(d5, setD) : nil) ?: [NSMutableDictionary dictionary];
    NSSet *setS = [NSSet setWithObjects:NSSet.class, NSMutableSet.class, NSString.class, nil];
    NSData *d6 = [NSData dataWithContentsOfFile:[self path:@"done.dat"]];
    NSData *d7 = [NSData dataWithContentsOfFile:[self path:@"donealbums.dat"]];
    _done = (d6 ? ADUnarchive(d6, setS) : nil) ?: [NSMutableSet set];
    _doneAlbums = (d7 ? ADUnarchive(d7, setS) : nil) ?: [NSMutableSet set];
    NSData *d8 = [NSData dataWithContentsOfFile:[self path:@"want.dat"]];
    NSData *d9 = [NSData dataWithContentsOfFile:[self path:@"pin.dat"]];
    _want = (d8 ? ADUnarchive(d8, setA) : nil) ?: [NSMutableArray array];
    _pin = (d9 ? ADUnarchive(d9, setS) : nil) ?: [NSMutableSet set];
    NSData *d10 = [NSData dataWithContentsOfFile:[self path:@"bm.dat"]];
    NSSet *setB = [NSSet setWithObjects:NSMutableArray.class, NSArray.class, NSDictionary.class, NSMutableDictionary.class, NSString.class, NSNumber.class, nil];
    _bm = (d10 ? ADUnarchive(d10, setB) : nil) ?: [NSMutableArray array];
    _bm = [_bm mutableCopy];
    // 跳过片头片尾：albumId → @{@"h":…, @"t":…}；读不出来时先备份成 .bad，再当空字典，绝不覆盖原文件
    NSData *d11 = [NSData dataWithContentsOfFile:[self path:@"skip.dat"]];
    NSSet *setK = [NSSet setWithObjects:NSMutableDictionary.class, NSDictionary.class, NSString.class, NSNumber.class, nil];
    id skipObj = d11.length ? ADUnarchive(d11, setK) : nil;
    if (d11.length && ![skipObj isKindOfClass:NSDictionary.class]) {
        NSLog(@"[AD] skip.dat 解档失败，已备份为 skip.dat.bad");
        [d11 writeToFile:[[self path:@"skip.dat"] stringByAppendingString:@".bad"] atomically:YES];
    }
    _skip = ([skipObj isKindOfClass:NSDictionary.class] ? [skipObj mutableCopy] : [NSMutableDictionary dictionary]);
}
- (void)reload { [self load]; [NSNotificationCenter.defaultCenter postNotificationName:@"ADDoneChanged" object:nil]; }
- (NSString *)docPath:(NSString *)name { return [self path:name]; }
- (NSArray<NSDictionary *> *)bookmarks { return _bm; }
- (void)addBookmark:(NSDictionary *)bm { if (bm) { [_bm insertObject:bm atIndex:0]; [self save]; } }
- (void)removeBookmark:(NSDictionary *)bm { [_bm removeObject:bm]; [self save]; }
- (void)saveOne:(id)obj name:(NSString *)n {
    [[NSKeyedArchiver archivedDataWithRootObject:obj requiringSecureCoding:NO error:nil] writeToFile:[self path:n] atomically:YES];
}
- (void)savePos { [self saveOne:_pos name:@"pos.dat"]; }
- (void)saveLast { [self saveOne:_last name:@"last.dat"]; }
- (void)saveInfo { [self saveOne:_info name:@"info.dat"]; }
// 播放进度类（pos/last/info）播放中每 0.7s 都在变：只标脏，10 秒合并落盘一次各自的文件，
// 不再每 tick 全量写 11 个文件。进度丢失窗口 ≤10 秒；退后台时 main.m 调全量 save 兜底。
- (void)markProgressDirty:(char)which {
    if (which == 'p') _posDirty = YES; else if (which == 'l') _lastDirty = YES; else _infoDirty = YES;
    if (_progressTimer) return;
    __weak typeof(self) w = self;
    _progressTimer = [NSTimer scheduledTimerWithTimeInterval:10 repeats:NO block:^(NSTimer *t) { [w flushProgress]; }];
}
- (void)flushProgress {
    [_progressTimer invalidate]; _progressTimer = nil;
    if (_posDirty) { _posDirty = NO; [self savePos]; }
    if (_lastDirty) { _lastDirty = NO; [self saveLast]; }
    if (_infoDirty) { _infoDirty = NO; [self saveInfo]; }
}
- (void)save {
    [_progressTimer invalidate]; _progressTimer = nil;
    _posDirty = _lastDirty = _infoDirty = NO;   // 下面全量写会把进度一并落盘
    [self saveOne:_fav name:@"fav.dat"];
    [self saveOne:_hist name:@"hist.dat"];
    [self saveOne:_pos name:@"pos.dat"];
    [self saveOne:_last name:@"last.dat"];
    [self saveOne:_info name:@"info.dat"];
    [self saveOne:_done name:@"done.dat"];
    [self saveOne:_doneAlbums name:@"donealbums.dat"];
    [self saveOne:_want name:@"want.dat"];
    [self saveOne:_pin name:@"pin.dat"];
    [self saveOne:_bm name:@"bm.dat"];
    [self saveOne:(_skip ?: @{}) name:@"skip.dat"];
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
    [self save];
}
- (void)touchHistory:(ADAlbum *)a {
    ADAlbum *hit = nil;
    for (ADAlbum *x in _hist) if ([x.albumId isEqualToString:a.albumId]) { hit = x; break; }
    BOOL wasFirst = (hit && _hist.firstObject == hit);
    if (hit) [_hist removeObject:hit];
    [_hist insertObject:a atIndex:0];
    while (_hist.count > 30) [_hist removeLastObject];
    [self save];
    // 新出现或顺序变化时通知首页重建“继续收听”（以前从不通知，移除后再听回不来）
    if (!wasFirst) [NSNotificationCenter.defaultCenter postNotificationName:@"ADContinueChanged" object:nil];
}
- (void)removeContinue:(NSString *)albumId {
    if (!albumId.length) return;
    for (ADAlbum *x in [_hist copy]) if ([x.albumId isEqualToString:albumId]) [_hist removeObject:x];
    [self save];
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
        [self save];
        [NSNotificationCenter.defaultCenter postNotificationName:@"ADDoneChanged" object:nil];
    }
}

- (BOOL)isAlbumDone:(NSString *)albumId {
    return albumId.length && [_doneAlbums containsObject:albumId];
}

- (void)setPosition:(double)sec for:(NSString *)trackId { if (trackId) { _pos[trackId] = @(sec); [self markProgressDirty:'p']; } }
- (NSArray<ADAlbum *> *)wants { return _want; }
- (BOOL)isWanted:(NSString *)albumId {
    for (ADAlbum *a in _want) if ([a.albumId isEqualToString:albumId]) return YES;
    return NO;
}
- (void)toggleWant:(ADAlbum *)a {
    ADAlbum *hit = nil;
    for (ADAlbum *x in _want) if ([x.albumId isEqualToString:a.albumId]) { hit = x; break; }
    if (hit) [_want removeObject:hit]; else [_want insertObject:a atIndex:0];
    [self save];
}
- (BOOL)isPinned:(NSString *)albumId { return albumId.length && [_pin containsObject:albumId]; }
- (void)togglePin:(NSString *)albumId {
    if (!albumId.length) return;
    if ([_pin containsObject:albumId]) [_pin removeObject:albumId]; else [_pin addObject:albumId];
    [self save];
}
- (void)removeHistory:(NSString *)albumId {
    if (!albumId.length) return;
    for (ADAlbum *x in [_hist copy]) if ([x.albumId isEqualToString:albumId]) [_hist removeObject:x];
    for (ADAlbum *x in [_fav copy]) if ([x.albumId isEqualToString:albumId]) [_fav removeObject:x];
    for (ADAlbum *x in [_want copy]) if ([x.albumId isEqualToString:albumId]) [_want removeObject:x];
    [self save];
}
- (NSString *)lastTrackOf:(NSString *)albumId { return albumId ? _last[albumId] : nil; }
- (NSDictionary *)lastInfoOf:(NSString *)albumId {
    id v = albumId ? _info[albumId] : nil;
    return [v isKindOfClass:NSDictionary.class] ? v : nil;
}
- (void)setLastInfo:(NSDictionary *)info album:(NSString *)albumId {
    BOOL fresh = (albumId && !_info[albumId]);
    if (albumId && info) { _info[albumId] = info; [self markProgressDirty:'i']; }
    if (fresh) [NSNotificationCenter.defaultCenter postNotificationName:@"ADContinueChanged" object:nil];
}
- (void)setLastTrack:(NSString *)trackId album:(NSString *)albumId {
    if (albumId && trackId) { _last[albumId] = trackId; [self markProgressDirty:'l']; }
}

// ── 跳过片头片尾 ────────────────────────────────
static double ADSkipSanitize(double v) {          // 负数（<-1 那种误传）、NaN 都当 0
    if (isnan(v) || v < 0) return 0;
    return v;
}

- (double)skipHeadOf:(NSString *)albumId {
    if (albumId.length) {
        id v = _skip[albumId];
        if ([v isKindOfClass:NSDictionary.class]) {
            id h = ((NSDictionary *)v)[@"h"];
            if ([h respondsToSelector:@selector(doubleValue)]) return ADSkipSanitize([h doubleValue]);
        }
    }
    return ADSkipSanitize([NSUserDefaults.standardUserDefaults doubleForKey:@"ad_skip_head"]);
}

- (double)skipTailOf:(NSString *)albumId {
    if (albumId.length) {
        id v = _skip[albumId];
        if ([v isKindOfClass:NSDictionary.class]) {
            id t = ((NSDictionary *)v)[@"t"];
            if ([t respondsToSelector:@selector(doubleValue)]) return ADSkipSanitize([t doubleValue]);
        }
    }
    return ADSkipSanitize([NSUserDefaults.standardUserDefaults doubleForKey:@"ad_skip_tail"]);
}

- (void)setSkipHead:(double)head tail:(double)tail forAlbum:(NSString *)albumId {
    if (!albumId.length) return;
    if (!_skip) _skip = [NSMutableDictionary dictionary];
    // 传 <0 的值当 0：表示“这本书不跳”，同时覆盖全局默认
    _skip[albumId] = @{@"h": @(ADSkipSanitize(head)), @"t": @(ADSkipSanitize(tail))};
    [self save];
}

- (BOOL)hasSkipOf:(NSString *)albumId {
    if (!albumId.length) return NO;
    return [_skip[albumId] isKindOfClass:NSDictionary.class];
}

- (void)clearSkipOfAlbum:(NSString *)albumId {
    if (!albumId.length || !_skip.count) return;
    if (!_skip[albumId]) return;
    [_skip removeObjectForKey:albumId];
    [self save];
}
@end

// ───────────────── 工具 ─────────────────
@implementation ADUtil
+ (UIColor *)brand { return UIColor.whiteColor; }                    // 整套界面改成黑白灰:强调色就是白
+ (UIColor *)swipe { return [UIColor colorWithWhite:0.32 alpha:1]; }     // 滑动操作按钮底色(系统固定白字,不能用白底)
+ (UIColor *)onBrand { return [UIColor colorWithWhite:0.07 alpha:1]; }   // 白底上的文字/图标
+ (UIColor *)bg { return [UIColor colorWithRed:0.03 green:0.03 blue:0.035 alpha:1]; }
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

static NSUInteger ADImgCost(UIImage *i) { return (NSUInteger)(i.size.width * i.scale * i.size.height * i.scale * 4); }
static NSCache *ADCoverCache(void) {
    static NSCache *cache; static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 200; cache.totalCostLimit = 60 * 1024 * 1024; });
    return cache;
}
+ (void)purgeMemoryCaches { [ADCoverCache() removeAllObjects]; }

// 磁盘文件名改用 URL 的 SHA1，避免 url.hash 碰撞串图/覆盖（旧 hash 命名的缓存不再命中，自然淘汰）
+ (NSString *)coverPath:(NSString *)url {
    const char *s = url.UTF8String ?: "";
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(s, (CC_LONG)strlen(s), digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA1_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return [[self coverDir] stringByAppendingPathComponent:[hex stringByAppendingString:@".jpg"]];
}

// 磁盘缓存上限约 50MB：超限按修改时间从旧到新删（后台队列执行，不挡界面）
+ (void)trimCoverDiskCache {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *dir = [self coverDir];
        NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
        unsigned long long total = 0;
        for (NSString *n in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            NSString *p = [dir stringByAppendingPathComponent:n];
            NSDictionary *a = [fm attributesOfItemAtPath:p error:nil];
            if (![a[NSFileType] isEqualToString:NSFileTypeRegular]) continue;
            total += [a fileSize];
            [files addObject:@{@"p": p, @"s": @([a fileSize]), @"d": [a fileModificationDate] ?: NSDate.distantPast}];
        }
        const unsigned long long cap = 50ULL * 1024 * 1024;
        if (total <= cap) return;
        [files sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) { return [x[@"d"] compare:y[@"d"]]; }];
        for (NSDictionary *f in files) {
            if (total <= cap) break;
            if ([fm removeItemAtPath:f[@"p"] error:nil]) total -= [f[@"s"] unsignedLongLongValue];
        }
    });
}

// 同 URL 在途合并：只发一个网络请求，多处等同一结果（仿 ADApi 的 inflight 写法）
static NSMutableDictionary<NSString *, NSMutableArray<void (^)(UIImage *)> *> *ADCoverInflight(void) {
    static NSMutableDictionary *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
+ (void)fetchCover:(NSString *)url resolved:(NSURL *)u done:(void (^)(UIImage *img))done {
    NSMutableDictionary *inflight = ADCoverInflight();
    @synchronized (inflight) {
        NSMutableArray *waiters = inflight[url];
        if (waiters) { [waiters addObject:[done copy]]; return; }
        inflight[url] = [NSMutableArray arrayWithObject:[done copy]];
    }
    NSString *path = [self coverPath:url];
    [[[NSURLSession sharedSession] dataTaskWithURL:u completionHandler:^(NSData *data, NSURLResponse *r, NSError *e) {
        NSHTTPURLResponse *hr = [r isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)r : nil;
        BOOL ok2xx = !hr || (hr.statusCode >= 200 && hr.statusCode < 300);
        UIImage *img = (data.length && ok2xx) ? [UIImage imageWithData:data] : nil;   // 只收 2xx 且能解码的图
        if (img) {
            [ADCoverCache() setObject:img forKey:url cost:ADImgCost(img)];
            [data writeToFile:path atomically:YES];
            [self trimCoverDiskCache];
        }
        NSArray *waiters;
        @synchronized (inflight) { waiters = inflight[url]; [inflight removeObjectForKey:url]; }
        dispatch_async(dispatch_get_main_queue(), ^{
            for (void (^w)(UIImage *) in waiters) w(img);
        });
    }] resume];
}

// 不依赖图片视图取封面:内存 → 磁盘 → 网络,回调在主线程
+ (void)coverImage:(NSString *)url done:(void (^)(UIImage *img))done {
    if (!url.length) { done(nil); return; }
    UIImage *hit = [ADCoverCache() objectForKey:url];
    if (hit) { done(hit); return; }
    UIImage *disk = [UIImage imageWithContentsOfFile:[self coverPath:url]];
    if (disk) { [ADCoverCache() setObject:disk forKey:url cost:ADImgCost(disk)]; done(disk); return; }
    NSURL *u = [url hasPrefix:@"http"] ? [NSURL URLWithString:url] : [NSURL URLWithString:[[ADConfig shared] url:url]];
    if (!u) { done(nil); return; }
    [self fetchCover:url resolved:u done:done];
}

static const void *kADCoverURLKey = &kADCoverURLKey;   // 图位当前要的 URL（关联对象），防 cell 复用串图
+ (void)cover:(UIImageView *)iv url:(NSString *)url {
    iv.contentMode = UIViewContentModeScaleAspectFill;
    iv.clipsToBounds = YES;
    iv.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    iv.image = nil;
    objc_setAssociatedObject(iv, kADCoverURLKey, url, OBJC_ASSOCIATION_COPY_NONATOMIC);
    if (!url.length) return;
    NSURL *u = [url hasPrefix:@"http"] ? [NSURL URLWithString:url] : [NSURL URLWithString:[[ADConfig shared] url:url]];
    if (!u) return;
    NSCache *cache = ADCoverCache();
    UIImage *hit = [cache objectForKey:url];
    if (hit) { iv.image = hit; [self togglePlaceholder:iv hidden:YES]; return; }
    UIImage *disk = [UIImage imageWithContentsOfFile:[self coverPath:url]];
    if (disk) { [self togglePlaceholder:iv hidden:YES];
        [cache setObject:disk forKey:url cost:ADImgCost(disk)];
        iv.image = disk;
        return;
    }
    [self fetchCover:url resolved:u done:^(UIImage *img) {
        if (!img) return;
        if (![objc_getAssociatedObject(iv, kADCoverURLKey) isEqualToString:url]) return;   // 图位已换内容，丢弃这张
        iv.image = img;
        [self togglePlaceholder:iv hidden:YES];
    }];
}
@end
